/*
 * MultiEQProperties.c
 *
 * HAL プロパティ（HasProperty / IsPropertySettable / GetPropertyDataSize /
 * GetPropertyData / SetPropertyData）の実装。
 *
 * 方針:
 *   - プロパティごとの「データサイズ」と「値」は 1 箇所（MEQ_PropertyInfo 系）で
 *     定義し、HasProperty は GetPropertyDataSize の成否で判定する。
 *     こうすると「Has は true なのに Size が失敗する」といった不整合が起きない。
 *   - GetPropertyData / SetPropertyData は、呼び出し側が渡した inDataSize を必ず
 *     検証する。固定長プロパティは不足していれば kAudioHardwareBadPropertySizeError、
 *     配列プロパティは渡されたサイズに収まる要素数だけ返す（HAL の慣習）。
 *   - 存在しないオブジェクトは kAudioHardwareBadObjectError、
 *     未知のセレクタは kAudioHardwareUnknownPropertyError を返す。
 *   - 返す CFString は +1（Create 系）で返し、解放は呼び出し側（HAL）が行う。
 */
#include "MultiEQDriver_Internal.h"

#include <stddef.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* 共通ヘルパ                                                                 */
/* ------------------------------------------------------------------------- */

/* 固定長の値を outData に書く。サイズ不足ならエラー。 */
#define MEQ_RETURN_SCALAR(TYPE, VALUE)                                   \
    do {                                                                 \
        if (inDataSize < (UInt32)sizeof(TYPE)) {                         \
            return kAudioHardwareBadPropertySizeError;                   \
        }                                                                \
        *(TYPE*)outData = (VALUE);                                       \
        *outDataSize = (UInt32)sizeof(TYPE);                             \
        return kAudioHardwareNoError;                                    \
    } while (0)

/* 1 から始まるデバイス番号付きの CFString を作る（例: "MultiEQ Virtual 1"）。 */
static CFStringRef MEQ_CreateIndexedString(const char* inPrefix, const char* inSeparator, UInt32 inDeviceIndex)
{
    return CFStringCreateWithFormat(NULL, NULL, CFSTR("%s%s%u"), inPrefix, inSeparator,
                                    (unsigned)(inDeviceIndex + 1u));
}

static CFStringRef MEQ_CreateDeviceUID(UInt32 inDeviceIndex)
{
    return MEQ_CreateIndexedString(kMEQ_DeviceUIDPrefix, "", inDeviceIndex);
}

/* 指定レートでのストリーム形式（Float32・インターリーブ・ネイティブエンディアン）。 */
static AudioStreamBasicDescription MEQ_MakeFormat(Float64 inSampleRate)
{
    const UInt32 ch = gMEQ.channelCount;
    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    f.mSampleRate = inSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
    f.mBytesPerPacket = kMEQ_BytesPerSample * ch;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = kMEQ_BytesPerSample * ch;
    f.mChannelsPerFrame = ch;
    f.mBitsPerChannel = 8u * kMEQ_BytesPerSample;
    return f;
}

/* 形式がこのドライバで扱えるものか（サンプルレート以外の項目を厳密に比較）。 */
static bool MEQ_IsSupportedFormat(const AudioStreamBasicDescription* inFormat)
{
    const AudioStreamBasicDescription ref = MEQ_MakeFormat(inFormat->mSampleRate);
    return inFormat->mFormatID == ref.mFormatID &&
           inFormat->mFormatFlags == ref.mFormatFlags &&
           inFormat->mBytesPerPacket == ref.mBytesPerPacket &&
           inFormat->mFramesPerPacket == ref.mFramesPerPacket &&
           inFormat->mBytesPerFrame == ref.mBytesPerFrame &&
           inFormat->mChannelsPerFrame == ref.mChannelsPerFrame &&
           inFormat->mBitsPerChannel == ref.mBitsPerChannel &&
           MEQ_IsSupportedSampleRate(inFormat->mSampleRate);
}

/* チャンネルレイアウトのバイト数（可変長構造体）。 */
static UInt32 MEQ_ChannelLayoutSize(void)
{
    return (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                    gMEQ.channelCount * sizeof(AudioChannelDescription));
}

/*
 * デバイスの scope に応じたストリーム一覧を作る。
 * global（および main/wildcard）なら入力→出力の順で両方、input なら入力のみ、
 * output なら出力のみ。outIDs が NULL なら個数だけ返す。
 */
static UInt32 MEQ_DeviceStreams(UInt32 inDeviceIndex, AudioObjectPropertyScope inScope, AudioObjectID* outIDs)
{
    AudioObjectID ids[2];
    UInt32 n = 0;
    if (inScope != kAudioObjectPropertyScopeOutput) {
        ids[n++] = MEQ_InputStreamID(inDeviceIndex);
    }
    if (inScope != kAudioObjectPropertyScopeInput) {
        ids[n++] = MEQ_OutputStreamID(inDeviceIndex);
    }
    if (outIDs != NULL) {
        memcpy(outIDs, ids, n * sizeof(AudioObjectID));
    }
    return n;
}

/* ------------------------------------------------------------------------- */
/* データサイズ                                                               */
/* ------------------------------------------------------------------------- */

static OSStatus MEQ_PlugInDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize)
{
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            *outDataSize = gMEQ.deviceCount * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioPlugInPropertyTranslateUIDToDevice:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus MEQ_DeviceDataSize(UInt32 inDeviceIndex, const AudioObjectPropertyAddress* inAddress,
                                   UInt32* outDataSize)
{
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyConfigurationApplication:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            *outDataSize = MEQ_DeviceStreams(inDeviceIndex, inAddress->mScope, NULL) * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            /* コントロールもカスタムプロパティも持たない。 */
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *outDataSize = kMEQ_SupportedSampleRateCount * (UInt32)sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *outDataSize = 2u * (UInt32)sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelLayout:
            *outDataSize = MEQ_ChannelLayoutSize();
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus MEQ_StreamDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize)
{
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outDataSize = kMEQ_SupportedSampleRateCount * (UInt32)sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

OSStatus MEQ_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                 pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                 UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize)
{
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    UInt32 index = 0;
    switch (MEQ_ResolveObject(inObjectID, &index)) {
        case kMEQ_Kind_PlugIn:       return MEQ_PlugInDataSize(inAddress, outDataSize);
        case kMEQ_Kind_Device:       return MEQ_DeviceDataSize(index, inAddress, outDataSize);
        case kMEQ_Kind_InputStream:
        case kMEQ_Kind_OutputStream: return MEQ_StreamDataSize(inAddress, outDataSize);
        default:                     return kAudioHardwareBadObjectError;
    }
}

Boolean MEQ_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                        pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress)
{
    UInt32 size = 0;
    return MEQ_GetPropertyDataSize(inDriver, inObjectID, inClientProcessID, inAddress, 0, NULL, &size) ==
           kAudioHardwareNoError;
}

OSStatus MEQ_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                Boolean* outIsSettable)
{
    if (inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    UInt32 size = 0;
    const OSStatus status = MEQ_GetPropertyDataSize(inDriver, inObjectID, inClientProcessID, inAddress, 0, NULL, &size);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    const MEQObjectKind kind = MEQ_ResolveObject(inObjectID, NULL);
    bool settable = false;
    if (kind == kMEQ_Kind_Device) {
        /* デバイスで変更できるのは公称サンプルレートだけ。 */
        settable = (inAddress->mSelector == kAudioDevicePropertyNominalSampleRate);
    } else if (kind == kMEQ_Kind_InputStream || kind == kMEQ_Kind_OutputStream) {
        /* 形式の設定は実質サンプルレート変更。IsActive は HAL が切り替える。 */
        settable = (inAddress->mSelector == kAudioStreamPropertyIsActive ||
                    inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                    inAddress->mSelector == kAudioStreamPropertyPhysicalFormat);
    }
    *outIsSettable = settable;
    return kAudioHardwareNoError;
}

/* ------------------------------------------------------------------------- */
/* 値の取得                                                                   */
/* ------------------------------------------------------------------------- */

static OSStatus MEQ_PlugInGet(const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize,
                              const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            MEQ_RETURN_SCALAR(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            MEQ_RETURN_SCALAR(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner:
            MEQ_RETURN_SCALAR(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer:
            MEQ_RETURN_SCALAR(CFStringRef, CFStringCreateWithCString(NULL, kMEQ_Manufacturer, kCFStringEncodingUTF8));
        case kAudioPlugInPropertyResourceBundle:
            /* リソースバンドルはプラグイン自身（空文字列 = 自分のバンドル）。 */
            MEQ_RETURN_SCALAR(CFStringRef, CFStringCreateWithCString(NULL, "", kCFStringEncodingUTF8));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            /* 配列は渡されたバッファに入る分だけ返す。 */
            const UInt32 capacity = inDataSize / (UInt32)sizeof(AudioObjectID);
            const UInt32 n = (capacity < gMEQ.deviceCount) ? capacity : gMEQ.deviceCount;
            AudioObjectID* ids = (AudioObjectID*)outData;
            for (UInt32 i = 0; i < n; ++i) {
                ids[i] = MEQ_DeviceObjectID(i);
            }
            *outDataSize = n * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            /* 修飾子として UID の CFString を受け取り、該当デバイスの ID を返す。 */
            if (inQualifierDataSize != sizeof(CFStringRef) || inQualifierData == NULL) {
                return kAudioHardwareBadPropertySizeError;
            }
            if (inDataSize < sizeof(AudioObjectID)) {
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef uid = *(const CFStringRef*)inQualifierData;
            AudioObjectID found = kAudioObjectUnknown;
            if (uid != NULL && CFGetTypeID(uid) == CFStringGetTypeID()) {
                for (UInt32 i = 0; i < gMEQ.deviceCount && found == kAudioObjectUnknown; ++i) {
                    CFStringRef candidate = MEQ_CreateDeviceUID(i);
                    if (candidate != NULL) {
                        if (CFStringCompare(uid, candidate, 0) == kCFCompareEqualTo) {
                            found = MEQ_DeviceObjectID(i);
                        }
                        CFRelease(candidate);
                    }
                }
            }
            *(AudioObjectID*)outData = found;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

/* 推奨チャンネルレイアウト。1/2ch は L/R、それ以降は Discrete_n とする。 */
static OSStatus MEQ_GetChannelLayout(UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    const UInt32 size = MEQ_ChannelLayoutSize();
    if (inDataSize < size) {
        return kAudioHardwareBadPropertySizeError;
    }
    AudioChannelLayout* layout = (AudioChannelLayout*)outData;
    memset(layout, 0, size);
    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
    layout->mChannelBitmap = 0;
    layout->mNumberChannelDescriptions = gMEQ.channelCount;
    for (UInt32 i = 0; i < gMEQ.channelCount; ++i) {
        AudioChannelLabel label;
        if (i == 0) {
            label = kAudioChannelLabel_Left;
        } else if (i == 1) {
            label = kAudioChannelLabel_Right;
        } else {
            label = kAudioChannelLabel_Discrete_0 | i;
        }
        layout->mChannelDescriptions[i].mChannelLabel = label;
        layout->mChannelDescriptions[i].mChannelFlags = 0;
    }
    *outDataSize = size;
    return kAudioHardwareNoError;
}

static OSStatus MEQ_DeviceGet(UInt32 inDeviceIndex, const AudioObjectPropertyAddress* inAddress,
                              UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    MEQDevice* d = &gMEQ.devices[inDeviceIndex];
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            MEQ_RETURN_SCALAR(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            MEQ_RETURN_SCALAR(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner:
            MEQ_RETURN_SCALAR(AudioObjectID, kMEQ_ObjectID_PlugIn);
        case kAudioObjectPropertyName:
            MEQ_RETURN_SCALAR(CFStringRef, MEQ_CreateIndexedString(kMEQ_DeviceNamePrefix, " ", inDeviceIndex));
        case kAudioObjectPropertyManufacturer:
            MEQ_RETURN_SCALAR(CFStringRef, CFStringCreateWithCString(NULL, kMEQ_Manufacturer, kCFStringEncodingUTF8));
        case kAudioDevicePropertyDeviceUID:
            MEQ_RETURN_SCALAR(CFStringRef, MEQ_CreateDeviceUID(inDeviceIndex));
        case kAudioDevicePropertyModelUID:
            MEQ_RETURN_SCALAR(CFStringRef, CFStringCreateWithCString(NULL, kMEQ_ModelUID, kCFStringEncodingUTF8));
        case kAudioDevicePropertyConfigurationApplication:
            /* 「Audio MIDI 設定」から設定できることを示す。 */
            MEQ_RETURN_SCALAR(CFStringRef, CFStringCreateWithCString(NULL, "com.apple.audio.AudioMIDISetup",
                                                                     kCFStringEncodingUTF8));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            AudioObjectID ids[2];
            const UInt32 total = MEQ_DeviceStreams(inDeviceIndex, inAddress->mScope, ids);
            const UInt32 capacity = inDataSize / (UInt32)sizeof(AudioObjectID);
            const UInt32 n = (capacity < total) ? capacity : total;
            memcpy(outData, ids, n * sizeof(AudioObjectID));
            *outDataSize = n * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
            /* 関連デバイスは自分自身のみ（配列だが要素は 1 つ）。 */
            if (inDataSize < sizeof(AudioObjectID)) {
                *outDataSize = 0;
                return kAudioHardwareNoError;
            }
            *(AudioObjectID*)outData = MEQ_DeviceObjectID(inDeviceIndex);
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyTransportType:
            MEQ_RETURN_SCALAR(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyClockDomain:
            /* 0 = 他デバイスと同期関係を主張しない。各デバイスが独立した時計を持つ。 */
            MEQ_RETURN_SCALAR(UInt32, 0u);
        case kAudioDevicePropertyDeviceIsAlive:
            MEQ_RETURN_SCALAR(UInt32, 1u);
        case kAudioDevicePropertyDeviceIsRunning: {
            os_unfair_lock_lock(&d->lock);
            const UInt32 running = (d->ioRunningCount > 0) ? 1u : 0u;
            os_unfair_lock_unlock(&d->lock);
            MEQ_RETURN_SCALAR(UInt32, running);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            /* 入力・出力どちらの既定デバイスにもなれる。 */
            MEQ_RETURN_SCALAR(UInt32, 1u);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            /* システム音（警告音など）の出力先は出力側のみ許可する。 */
            MEQ_RETURN_SCALAR(UInt32, (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0u : 1u);
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
            /* 実ハードウェアを持たないので、遅延も安全余裕も 0。 */
            MEQ_RETURN_SCALAR(UInt32, 0u);
        case kAudioDevicePropertyIsHidden:
            MEQ_RETURN_SCALAR(UInt32, 0u);
        case kAudioDevicePropertyZeroTimeStampPeriod:
            MEQ_RETURN_SCALAR(UInt32, kMEQ_ZeroTimeStampPeriod);
        case kAudioDevicePropertyNominalSampleRate:
            MEQ_RETURN_SCALAR(Float64, atomic_load(&d->sampleRate));
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            const UInt32 capacity = inDataSize / (UInt32)sizeof(AudioValueRange);
            const UInt32 n = (capacity < kMEQ_SupportedSampleRateCount) ? capacity : kMEQ_SupportedSampleRateCount;
            AudioValueRange* ranges = (AudioValueRange*)outData;
            for (UInt32 i = 0; i < n; ++i) {
                ranges[i].mMinimum = kMEQ_SupportedSampleRates[i];
                ranges[i].mMaximum = kMEQ_SupportedSampleRates[i];
            }
            *outDataSize = n * (UInt32)sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2u * sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            UInt32* channels = (UInt32*)outData;
            channels[0] = 1;
            channels[1] = 2;
            *outDataSize = 2u * (UInt32)sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelLayout:
            return MEQ_GetChannelLayout(inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus MEQ_StreamGet(UInt32 inDeviceIndex, bool inIsInput, const AudioObjectPropertyAddress* inAddress,
                              UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    MEQDevice* d = &gMEQ.devices[inDeviceIndex];
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            MEQ_RETURN_SCALAR(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            MEQ_RETURN_SCALAR(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            MEQ_RETURN_SCALAR(AudioObjectID, MEQ_DeviceObjectID(inDeviceIndex));
        case kAudioObjectPropertyName:
            MEQ_RETURN_SCALAR(CFStringRef, CFStringCreateWithCString(NULL, inIsInput ? "Input" : "Output",
                                                                     kCFStringEncodingUTF8));
        case kAudioObjectPropertyOwnedObjects:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
            MEQ_RETURN_SCALAR(UInt32, atomic_load(inIsInput ? &d->inputStreamActive : &d->outputStreamActive));
        case kAudioStreamPropertyDirection:
            /* 1 = 入力、0 = 出力（HAL の約束）。 */
            MEQ_RETURN_SCALAR(UInt32, inIsInput ? 1u : 0u);
        case kAudioStreamPropertyTerminalType:
            MEQ_RETURN_SCALAR(UInt32, inIsInput ? kAudioStreamTerminalTypeMicrophone
                                                : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel:
            /* 各方向にストリームは 1 本だけなので、どちらもチャンネル 1 から始まる。 */
            MEQ_RETURN_SCALAR(UInt32, 1u);
        case kAudioStreamPropertyLatency:
            MEQ_RETURN_SCALAR(UInt32, 0u);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            /* 仮想形式と物理形式は同一（変換を一切しない）。 */
            MEQ_RETURN_SCALAR(AudioStreamBasicDescription, MEQ_MakeFormat(atomic_load(&d->sampleRate)));
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            const UInt32 capacity = inDataSize / (UInt32)sizeof(AudioStreamRangedDescription);
            const UInt32 n = (capacity < kMEQ_SupportedSampleRateCount) ? capacity : kMEQ_SupportedSampleRateCount;
            AudioStreamRangedDescription* formats = (AudioStreamRangedDescription*)outData;
            for (UInt32 i = 0; i < n; ++i) {
                formats[i].mFormat = MEQ_MakeFormat(kMEQ_SupportedSampleRates[i]);
                formats[i].mSampleRateRange.mMinimum = kMEQ_SupportedSampleRates[i];
                formats[i].mSampleRateRange.mMaximum = kMEQ_SupportedSampleRates[i];
            }
            *outDataSize = n * (UInt32)sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

OSStatus MEQ_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                             pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                             UInt32 inQualifierDataSize, const void* inQualifierData,
                             UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    (void)inDriver; (void)inClientProcessID;
    if (inAddress == NULL || outDataSize == NULL || (outData == NULL && inDataSize > 0)) {
        return kAudioHardwareIllegalOperationError;
    }
    UInt32 index = 0;
    switch (MEQ_ResolveObject(inObjectID, &index)) {
        case kMEQ_Kind_PlugIn:
            return MEQ_PlugInGet(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
        case kMEQ_Kind_Device:
            return MEQ_DeviceGet(index, inAddress, inDataSize, outDataSize, outData);
        case kMEQ_Kind_InputStream:
            return MEQ_StreamGet(index, true, inAddress, inDataSize, outDataSize, outData);
        case kMEQ_Kind_OutputStream:
            return MEQ_StreamGet(index, false, inAddress, inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

/* ------------------------------------------------------------------------- */
/* 値の設定                                                                   */
/* ------------------------------------------------------------------------- */

static OSStatus MEQ_DeviceSet(UInt32 inDeviceIndex, const AudioObjectPropertyAddress* inAddress,
                              UInt32 inDataSize, const void* inData)
{
    switch (inAddress->mSelector) {
        case kAudioDevicePropertyNominalSampleRate: {
            if (inDataSize != sizeof(Float64)) {
                return kAudioHardwareBadPropertySizeError;
            }
            const Float64 rate = *(const Float64*)inData;
            if (!MEQ_IsSupportedSampleRate(rate)) {
                return kAudioHardwareIllegalOperationError;
            }
            /* 実際の変更は host 経由の PerformDeviceConfigurationChange で行う。 */
            return MEQ_RequestSampleRateChange(inDeviceIndex, rate);
        }
        default: {
            /* 存在はするが変更できないプロパティか、そもそも存在しないか。 */
            UInt32 size = 0;
            return (MEQ_DeviceDataSize(inDeviceIndex, inAddress, &size) == kAudioHardwareNoError)
                       ? kAudioHardwareUnsupportedOperationError
                       : kAudioHardwareUnknownPropertyError;
        }
    }
}

static OSStatus MEQ_StreamSet(UInt32 inDeviceIndex, bool inIsInput, const AudioObjectPropertyAddress* inAddress,
                              UInt32 inDataSize, const void* inData)
{
    MEQDevice* d = &gMEQ.devices[inDeviceIndex];
    switch (inAddress->mSelector) {
        case kAudioStreamPropertyIsActive: {
            if (inDataSize != sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            const UInt32 active = (*(const UInt32*)inData != 0) ? 1u : 0u;
            _Atomic(UInt32)* slot = inIsInput ? &d->inputStreamActive : &d->outputStreamActive;
            const UInt32 previous = atomic_exchange(slot, active);
            /* 値が変わったときだけ HAL に通知する（不要な通知ループを避ける）。 */
            if (previous != active && gMEQ.host != NULL && gMEQ.host->PropertiesChanged != NULL) {
                const AudioObjectPropertyAddress changed = {
                    kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
                };
                gMEQ.host->PropertiesChanged(gMEQ.host,
                                             inIsInput ? MEQ_InputStreamID(inDeviceIndex)
                                                       : MEQ_OutputStreamID(inDeviceIndex),
                                             1, &changed);
            }
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            if (inDataSize != sizeof(AudioStreamBasicDescription)) {
                return kAudioHardwareBadPropertySizeError;
            }
            const AudioStreamBasicDescription* format = (const AudioStreamBasicDescription*)inData;
            if (!MEQ_IsSupportedFormat(format)) {
                return kAudioDeviceUnsupportedFormatError;
            }
            /* 形式の違いはサンプルレートだけなので、レート変更として扱う。 */
            return MEQ_RequestSampleRateChange(inDeviceIndex, format->mSampleRate);
        }
        default: {
            UInt32 size = 0;
            return (MEQ_StreamDataSize(inAddress, &size) == kAudioHardwareNoError)
                       ? kAudioHardwareUnsupportedOperationError
                       : kAudioHardwareUnknownPropertyError;
        }
    }
}

OSStatus MEQ_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                             pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                             UInt32 inQualifierDataSize, const void* inQualifierData,
                             UInt32 inDataSize, const void* inData)
{
    (void)inDriver; (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inAddress == NULL || inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    UInt32 index = 0;
    switch (MEQ_ResolveObject(inObjectID, &index)) {
        case kMEQ_Kind_PlugIn: {
            /* プラグインオブジェクトに変更可能なプロパティは無い。 */
            UInt32 size = 0;
            return (MEQ_PlugInDataSize(inAddress, &size) == kAudioHardwareNoError)
                       ? kAudioHardwareUnsupportedOperationError
                       : kAudioHardwareUnknownPropertyError;
        }
        case kMEQ_Kind_Device:       return MEQ_DeviceSet(index, inAddress, inDataSize, inData);
        case kMEQ_Kind_InputStream:  return MEQ_StreamSet(index, true, inAddress, inDataSize, inData);
        case kMEQ_Kind_OutputStream: return MEQ_StreamSet(index, false, inAddress, inDataSize, inData);
        default:                     return kAudioHardwareBadObjectError;
    }
}
