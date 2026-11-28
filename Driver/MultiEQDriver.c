/*
 * MultiEQDriver.c
 *
 * MultiEQ 仮想ループバックドライバ本体。
 *
 * 役割:
 *   - CFPlugIn のファクトリ関数 MultiEQDriver_Create を公開する（唯一の公開シンボル）。
 *   - AudioServerPlugInDriverInterface の vtable を実装する。
 *   - N 台（1〜16）のループバックデバイスを提供する。デバイス k の出力に書かれた
 *     音声は、同じデバイス k の入力からそのまま読み出せる（BlackHole と同じ考え方）。
 *
 * 設計の要点:
 *   - 台数 N とチャンネル数は、バンドル自身の Info.plist のキー
 *     MultiEQDeviceCount / MultiEQChannelCount から読む。インストーラが plist を
 *     書き換えた後に再署名する前提（署名は plist も封印するため）。
 *   - 時刻管理は NullAudio / BlackHole と同じ方式。IO 開始時刻を起点にして、
 *     mach_absolute_time と「1 フレームあたりの host tick 数」から
 *     ゼロタイムスタンプを計算する。
 *   - 実時間経路（GetZeroTimeStamp / DoIOOperation など）ではメモリ確保も
 *     ブロッキングロックも行わない。必要な値は _Atomic で共有する。
 *
 * プロパティ処理は MultiEQProperties.c に分離している。
 */
#include "MultiEQDriver_Internal.h"

#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>

/* ------------------------------------------------------------------------- */
/* 定数・グローバル状態                                                        */
/* ------------------------------------------------------------------------- */

/* 対応サンプルレート。HAL に AvailableNominalSampleRates として提示する。 */
const Float64 kMEQ_SupportedSampleRates[] = { 44100.0, 48000.0, 88200.0, 96000.0 };
const UInt32  kMEQ_SupportedSampleRateCount =
    (UInt32)(sizeof(kMEQ_SupportedSampleRates) / sizeof(kMEQ_SupportedSampleRates[0]));

/* リングバッファの添字計算用マスク（kMEQ_RingBufferFrames は 2 の冪）。 */
_Static_assert((kMEQ_RingBufferFrames & (kMEQ_RingBufferFrames - 1u)) == 0u,
               "kMEQ_RingBufferFrames must be a power of two");
#define kMEQ_RingMask ((UInt64)kMEQ_RingBufferFrames - 1u)

MEQState gMEQ = { 0 };

/* 設定読み込みとリング確保を一度だけ行うための dispatch_once トークン。 */
static dispatch_once_t sMEQConfigureOnce;

/* ------------------------------------------------------------------------- */
/* ユーティリティ                                                             */
/* ------------------------------------------------------------------------- */

bool MEQ_IsSupportedSampleRate(Float64 inRate)
{
    for (UInt32 i = 0; i < kMEQ_SupportedSampleRateCount; ++i) {
        if (kMEQ_SupportedSampleRates[i] == inRate) {
            return true;
        }
    }
    return false;
}

MEQObjectKind MEQ_ResolveObject(AudioObjectID inObjectID, UInt32* outDeviceIndex)
{
    if (inObjectID == kMEQ_ObjectID_PlugIn) {
        return kMEQ_Kind_PlugIn;
    }
    if (inObjectID < kMEQ_DeviceIDBase) {
        /* 0（kAudioObjectUnknown）など。 */
        return kMEQ_Kind_Unknown;
    }
    const UInt32 rel = inObjectID - kMEQ_DeviceIDBase;
    const UInt32 index = rel / kMEQ_DeviceIDStride;
    const UInt32 offset = rel % kMEQ_DeviceIDStride;
    if (index >= gMEQ.deviceCount) {
        return kMEQ_Kind_Unknown;
    }
    if (outDeviceIndex != NULL) {
        *outDeviceIndex = index;
    }
    switch (offset) {
        case 0:                       return kMEQ_Kind_Device;
        case kMEQ_InputStreamOffset:  return kMEQ_Kind_InputStream;
        case kMEQ_OutputStreamOffset: return kMEQ_Kind_OutputStream;
        default:                      return kMEQ_Kind_Unknown; /* 予約領域（未使用 ID） */
    }
}

/*
 * サンプルレートから 1 フレームあたりの host tick 数を求める。
 * hostTicksPerSecond はファクトリ時に一度だけ計算済み。
 */
static Float64 MEQ_HostTicksPerFrame(Float64 inSampleRate)
{
    return gMEQ.hostTicksPerSecond / inSampleRate;
}

/*
 * CFNumber / CFString（数字）から整数を取り出す。plist を手で編集された場合に
 * 文字列で入っていても受け付けるようにしている。取り出せなければ false。
 */
static bool MEQ_CFTypeToSInt32(CFTypeRef inValue, SInt32* outValue)
{
    if (inValue == NULL) {
        return false;
    }
    if (CFGetTypeID(inValue) == CFNumberGetTypeID()) {
        return CFNumberGetValue((CFNumberRef)inValue, kCFNumberSInt32Type, outValue);
    }
    if (CFGetTypeID(inValue) == CFStringGetTypeID()) {
        const SInt32 v = CFStringGetIntValue((CFStringRef)inValue);
        /* CFStringGetIntValue は解析失敗時に 0 を返す。0 はどのみち範囲外なので弾かれる。 */
        *outValue = v;
        return true;
    }
    return false;
}

/* 環境変数から整数を読む。未設定・不正なら false。 */
static bool MEQ_EnvToSInt32(const char* inName, SInt32* outValue)
{
    const char* s = getenv(inName);
    if (s == NULL || *s == '\0') {
        return false;
    }
    char* end = NULL;
    const long v = strtol(s, &end, 10);
    if (end == s || *end != '\0') {
        return false;
    }
    *outValue = (SInt32)v;
    return true;
}

static UInt32 MEQ_Clamp(SInt32 inValue, UInt32 inMin, UInt32 inMax)
{
    if (inValue < (SInt32)inMin) {
        return inMin;
    }
    if (inValue > (SInt32)inMax) {
        return inMax;
    }
    return (UInt32)inValue;
}

/*
 * 台数・チャンネル数を決める。
 *
 * 優先順位:
 *   1. バンドル（識別子 ws.kazu.multieq.driver）の Info.plist のキー
 *   2. バンドルを識別子で引けない場合に限り、環境変数
 *      MULTIEQ_DRIVER_DEVICE_COUNT / MULTIEQ_DRIVER_CHANNEL_COUNT
 *      （テストハーネスが dlopen で直接読み込む場合のための逃げ道）
 *   3. 既定値（2 台・2ch）
 * いずれの経路でも範囲外の値はクランプする。
 */
static void MEQ_ReadConfiguration(UInt32* outDeviceCount, UInt32* outChannelCount)
{
    SInt32 deviceCount = (SInt32)kMEQ_DefaultDeviceCount;
    SInt32 channelCount = (SInt32)kMEQ_DefaultChannelCount;

    CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR(kMEQ_BundleID));
    if (bundle != NULL) {
        SInt32 v = 0;
        if (MEQ_CFTypeToSInt32(CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR(kMEQ_PlistKeyDeviceCount)), &v)) {
            deviceCount = v;
        }
        if (MEQ_CFTypeToSInt32(CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR(kMEQ_PlistKeyChannelCount)), &v)) {
            channelCount = v;
        }
    } else {
        SInt32 v = 0;
        if (MEQ_EnvToSInt32(kMEQ_EnvDeviceCount, &v)) {
            deviceCount = v;
        }
        if (MEQ_EnvToSInt32(kMEQ_EnvChannelCount, &v)) {
            channelCount = v;
        }
    }

    *outDeviceCount = MEQ_Clamp(deviceCount, kMEQ_MinDevices, kMEQ_MaxDevices);
    *outChannelCount = MEQ_Clamp(channelCount, kMEQ_MinChannels, kMEQ_MaxChannels);
}

/*
 * 設定を読み込み、全デバイスの状態とリングバッファを用意する。
 * dispatch_once から一度だけ呼ばれる。
 *
 * Initialize ではなくファクトリ時に行うのは、HAL が Initialize より前に
 * プロパティを問い合わせることは無いものの、テストや将来の変更で順序が
 * 崩れても deviceCount が 0 のまま参照される事態を避けるため。
 */
static void MEQ_Configure(void* inContext)
{
    (void)inContext;

    mach_timebase_info_data_t timebase = { 0, 0 };
    mach_timebase_info(&timebase);
    /* host tick → ns が numer/denom なので、1 秒 = 1e9 * denom / numer tick。 */
    gMEQ.hostTicksPerSecond = (timebase.numer != 0)
        ? (1.0e9 * (Float64)timebase.denom / (Float64)timebase.numer)
        : 1.0e9;

    UInt32 deviceCount = 0;
    UInt32 channelCount = 0;
    MEQ_ReadConfiguration(&deviceCount, &channelCount);
    gMEQ.channelCount = channelCount;

    const size_t ringSamples = (size_t)kMEQ_RingBufferFrames * channelCount;
    UInt32 allocated = 0;
    for (UInt32 i = 0; i < deviceCount; ++i) {
        MEQDevice* d = &gMEQ.devices[i];
        d->lock = OS_UNFAIR_LOCK_INIT;
        d->ioRunningCount = 0;
        atomic_store(&d->sampleRate, kMEQ_DefaultSampleRate);
        atomic_store(&d->hostTicksPerFrame, MEQ_HostTicksPerFrame(kMEQ_DefaultSampleRate));
        atomic_store(&d->anchorHostTime, (UInt64)0);
        atomic_store(&d->numberTimeStamps, (UInt64)0);
        atomic_store(&d->inputStreamActive, (UInt32)1);
        atomic_store(&d->outputStreamActive, (UInt32)1);
        /* calloc で 0 埋め済みのメモリを得る。確保失敗時はそこで台数を打ち切る。 */
        d->ring = (Float32*)calloc(ringSamples, sizeof(Float32));
        if (d->ring == NULL) {
            break;
        }
        ++allocated;
    }
    /* 確保に成功した台数だけを公開する（0 台でもプラグイン自体は生かしておく）。 */
    gMEQ.deviceCount = allocated;
    gMEQ.configured = true;
}

/* ------------------------------------------------------------------------- */
/* IUnknown                                                                  */
/* ------------------------------------------------------------------------- */

static AudioServerPlugInDriverInterface gMEQInterface;
static AudioServerPlugInDriverInterface* gMEQInterfacePtr = &gMEQInterface;
static AudioServerPlugInDriverRef gMEQDriverRef = &gMEQInterfacePtr;

static HRESULT MEQ_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface)
{
    if (inDriver != gMEQDriverRef || outInterface == NULL) {
        return kAudioHardwareBadObjectError;
    }
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    HRESULT result = E_NOINTERFACE;
    /* IUnknown か AudioServerPlugInDriverInterface のどちらかなら自分自身を返す。 */
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gMEQ.refCount, 1u);
        *outInterface = gMEQDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG MEQ_AddRef(void* inDriver)
{
    if (inDriver != gMEQDriverRef) {
        return 0;
    }
    return atomic_fetch_add(&gMEQ.refCount, 1u) + 1u;
}

static ULONG MEQ_Release(void* inDriver)
{
    if (inDriver != gMEQDriverRef) {
        return 0;
    }
    /*
     * ドライバはシングルトンで、参照が 0 になっても破棄しない（HAL は通常
     * プラグインをアンロードしないため）。0 未満にならないことだけ保証する。
     */
    UInt32 current = atomic_load(&gMEQ.refCount);
    while (current > 0) {
        if (atomic_compare_exchange_weak(&gMEQ.refCount, &current, current - 1u)) {
            return current - 1u;
        }
    }
    return 0;
}

/* ------------------------------------------------------------------------- */
/* 基本操作                                                                   */
/* ------------------------------------------------------------------------- */

static OSStatus MEQ_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)
{
    if (inDriver != gMEQDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    /* ファクトリ経由でない呼び出し順にも備えて、ここでも一度だけ設定する。 */
    dispatch_once_f(&sMEQConfigureOnce, NULL, MEQ_Configure);
    gMEQ.host = inHost;
    return kAudioHardwareNoError;
}

/* デバイスは固定台数なので、HAL からの動的生成・破棄には対応しない。 */
static OSStatus MEQ_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                 const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID)
{
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus MEQ_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

/* クライアントごとの状態は持たないので、ID の検証だけ行う。 */
static OSStatus MEQ_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                    const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inClientInfo;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, NULL) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus MEQ_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                       const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inClientInfo;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, NULL) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

/* ------------------------------------------------------------------------- */
/* 構成変更（サンプルレート）                                                  */
/* ------------------------------------------------------------------------- */

/*
 * dispatch_async_f に渡すコンテキスト。ポインタ幅の整数に
 * 「デバイス番号（上位 32bit）＋サンプルレート整数値（下位 32bit）」を詰める。
 * ヒープ確保を避けるための工夫で、対応レートはすべて整数 Hz なので精度は落ちない。
 */
static void MEQ_RequestChangeOnQueue(void* inContext)
{
    const uint64_t packed = (uint64_t)(uintptr_t)inContext;
    const UInt32 deviceIndex = (UInt32)(packed >> 32);
    const UInt64 rate = packed & 0xFFFFFFFFull;
    AudioServerPlugInHostRef host = gMEQ.host;
    if (host != NULL && host->RequestDeviceConfigurationChange != NULL) {
        /* inChangeAction にサンプルレート（Hz）をそのまま入れる。 */
        host->RequestDeviceConfigurationChange(host, MEQ_DeviceObjectID(deviceIndex), rate, NULL);
    }
}

OSStatus MEQ_RequestSampleRateChange(UInt32 inDeviceIndex, Float64 inRate)
{
    if (inDeviceIndex >= gMEQ.deviceCount) {
        return kAudioHardwareBadObjectError;
    }
    if (!MEQ_IsSupportedSampleRate(inRate)) {
        return kAudioHardwareIllegalOperationError;
    }
    if (atomic_load(&gMEQ.devices[inDeviceIndex].sampleRate) == inRate) {
        /* 同じ値なら何もしない（HAL に余計な構成変更をさせない）。 */
        return kAudioHardwareNoError;
    }
    if (gMEQ.host == NULL) {
        return kAudioHardwareNotRunningError;
    }
    /* 32bit を超えるポインタ幅を前提にしている（arm64 / x86_64 とも 64bit）。 */
    _Static_assert(sizeof(uintptr_t) >= 8, "packing requires 64-bit pointers");
    const uint64_t packed = ((uint64_t)inDeviceIndex << 32) | (uint64_t)(UInt32)inRate;
    dispatch_async_f(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),
                     (void*)(uintptr_t)packed, MEQ_RequestChangeOnQueue);
    return kAudioHardwareNoError;
}

static OSStatus MEQ_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                     AudioObjectID inDeviceObjectID,
                                                     UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inChangeInfo;
    UInt32 index = 0;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, &index) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    const Float64 rate = (Float64)inChangeAction;
    if (!MEQ_IsSupportedSampleRate(rate)) {
        return kAudioHardwareIllegalOperationError;
    }
    /*
     * HAL は構成変更の前に IO を止めるので、ここで IO スレッドと競合することは
     * 無い。それでも値は atomic に書き、lock で StartIO との順序も揃えておく。
     */
    MEQDevice* d = &gMEQ.devices[index];
    os_unfair_lock_lock(&d->lock);
    atomic_store(&d->sampleRate, rate);
    atomic_store(&d->hostTicksPerFrame, MEQ_HostTicksPerFrame(rate));
    os_unfair_lock_unlock(&d->lock);
    return kAudioHardwareNoError;
}

/* 要求を取り消された場合は何も適用していないので、何もしない。 */
static OSStatus MEQ_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                   AudioObjectID inDeviceObjectID,
                                                   UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, NULL) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

/* ------------------------------------------------------------------------- */
/* IO                                                                        */
/* ------------------------------------------------------------------------- */

static OSStatus MEQ_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    UInt32 index = 0;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, &index) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    MEQDevice* d = &gMEQ.devices[index];
    OSStatus result = kAudioHardwareNoError;
    os_unfair_lock_lock(&d->lock);
    if (d->ioRunningCount == UINT32_MAX) {
        result = kAudioHardwareIllegalOperationError;
    } else if (d->ioRunningCount == 0) {
        /*
         * 最初のクライアントが IO を始めるときだけ時計とリングを初期化する。
         * 前回の IO の残りが新しいセッションで再生されないよう、リングは 0 で埋める。
         * この時点では IO スレッドは動いていないので、memset と競合しない。
         */
        memset(d->ring, 0, (size_t)kMEQ_RingBufferFrames * gMEQ.channelCount * sizeof(Float32));
        atomic_store(&d->numberTimeStamps, (UInt64)0);
        atomic_store(&d->anchorHostTime, mach_absolute_time());
        d->ioRunningCount = 1;
    } else {
        ++d->ioRunningCount;
    }
    os_unfair_lock_unlock(&d->lock);
    return result;
}

static OSStatus MEQ_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    UInt32 index = 0;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, &index) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    MEQDevice* d = &gMEQ.devices[index];
    OSStatus result = kAudioHardwareNoError;
    os_unfair_lock_lock(&d->lock);
    if (d->ioRunningCount == 0) {
        /* StartIO と対になっていない呼び出し。 */
        result = kAudioHardwareIllegalOperationError;
    } else {
        --d->ioRunningCount;
    }
    os_unfair_lock_unlock(&d->lock);
    return result;
}

/*
 * ゼロタイムスタンプを返す（実時間経路）。
 *
 * NullAudio と同じ考え方: IO 開始時刻 anchor から、周期
 * kMEQ_ZeroTimeStampPeriod フレームごとに 1 つずつタイムスタンプが進む。
 * 現在時刻が「次のタイムスタンプの時刻」を過ぎていたらカウンタを進める。
 * numberTimeStamps を更新するのはデバイスの IO スレッドだけなので、
 * ロック無しの atomic 読み書きで十分。
 */
static OSStatus MEQ_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                     UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime,
                                     UInt64* outSeed) CA_REALTIME_API
{
    (void)inClientID;
    UInt32 index = 0;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, &index) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    MEQDevice* d = &gMEQ.devices[index];
    /*
     * mach_absolute_time は SDK 上 nonblocking 注釈が付いていないため
     * -Wfunction-effects が警告するが、実体は commpage を読むだけの
     * ロック・システムコール無しの関数で、NullAudio / BlackHole も IO 経路で
     * 使っている。ここだけ警告を抑止する。
     */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wfunction-effects"
    const UInt64 now = mach_absolute_time();
#pragma clang diagnostic pop
    const Float64 ticksPerPeriod = atomic_load(&d->hostTicksPerFrame) * (Float64)kMEQ_ZeroTimeStampPeriod;
    const UInt64 anchor = atomic_load(&d->anchorHostTime);
    UInt64 count = atomic_load(&d->numberTimeStamps);

    const UInt64 nextHostTime = anchor + (UInt64)((Float64)(count + 1u) * ticksPerPeriod);
    if (nextHostTime <= now) {
        ++count;
        atomic_store(&d->numberTimeStamps, count);
    }
    *outSampleTime = (Float64)(count * kMEQ_ZeroTimeStampPeriod);
    *outHostTime = anchor + (UInt64)((Float64)count * ticksPerPeriod);
    /* 時計の不連続は起こさないので seed は常に 1。 */
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus MEQ_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                      UInt32 inClientID, UInt32 inOperationID,
                                      Boolean* outWillDo, Boolean* outWillDoInPlace)
{
    (void)inClientID;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, NULL) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    /* 入力の読み出しと、ミックス済み出力の書き込みだけを行う。どちらも in-place。 */
    const bool willDo = (inOperationID == kAudioServerPlugInIOOperationReadInput ||
                         inOperationID == kAudioServerPlugInIOOperationWriteMix);
    if (outWillDo != NULL) {
        *outWillDo = willDo;
    }
    if (outWillDoInPlace != NULL) {
        *outWillDoInPlace = true;
    }
    return kAudioHardwareNoError;
}

static OSStatus MEQ_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                     UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                     const AudioServerPlugInIOCycleInfo* inIOCycleInfo) CA_REALTIME_API
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, NULL) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

/*
 * サンプル時刻をリング上のフレーム位置に変換する。
 * サンプル時刻は Float64 だが整数フレームで来る。負値は通常来ないが、
 * 万一来ても 2 の補数のビットマスクで正しく巡回位置になる。
 */
static inline UInt64 MEQ_RingFrameIndex(Float64 inSampleTime) CA_REALTIME_API
{
    return ((UInt64)(SInt64)inSampleTime) & kMEQ_RingMask;
}

/*
 * リングへ frames フレームを書き込む（巡回を 2 回の memcpy に分ける）。
 * frames は呼び出し側で kMEQ_RingBufferFrames 以下に制限済み。
 */
static void MEQ_RingWrite(Float32* ring, UInt32 channels, UInt64 startFrame,
                          const Float32* src, UInt32 frames) CA_REALTIME_API
{
    const UInt64 firstFrames = kMEQ_RingBufferFrames - startFrame;
    const UInt64 n1 = (frames < firstFrames) ? frames : firstFrames;
    memcpy(ring + startFrame * channels, src, (size_t)(n1 * channels * sizeof(Float32)));
    if (n1 < frames) {
        memcpy(ring, src + n1 * channels, (size_t)((frames - n1) * channels * sizeof(Float32)));
    }
}

/*
 * リングから frames フレームを読み出し、読んだ領域を 0 で消す。
 *
 * 消す理由: 出力側のクライアントが止まった（WriteMix が来なくなった）後も
 * 入力側が動き続けると、消さない限り古い音がリング 1 周ごとに繰り返し
 * 聞こえてしまう。読み出し位置は書き込み位置より常に後ろにあるため、
 * 読んだ直後に消しても、まだ読まれていない新しいデータを壊すことはない。
 */
static void MEQ_RingReadAndClear(Float32* ring, UInt32 channels, UInt64 startFrame,
                                 Float32* dst, UInt32 frames) CA_REALTIME_API
{
    const UInt64 firstFrames = kMEQ_RingBufferFrames - startFrame;
    const UInt64 n1 = (frames < firstFrames) ? frames : firstFrames;
    const size_t bytes1 = (size_t)(n1 * channels * sizeof(Float32));
    memcpy(dst, ring + startFrame * channels, bytes1);
    memset(ring + startFrame * channels, 0, bytes1);
    if (n1 < frames) {
        const size_t bytes2 = (size_t)((frames - n1) * channels * sizeof(Float32));
        memcpy(dst + n1 * channels, ring, bytes2);
        memset(ring, 0, bytes2);
    }
}

static OSStatus MEQ_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                  AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                                  UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                  void* ioMainBuffer, void* ioSecondaryBuffer) CA_REALTIME_API
{
    (void)inClientID; (void)ioSecondaryBuffer;
    UInt32 index = 0;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, &index) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    if (inIOCycleInfo == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (ioMainBuffer == NULL || inIOBufferFrameSize == 0) {
        /* 処理すべきデータが無い。エラーにすると HAL が IO を止めるので成功扱い。 */
        return kAudioHardwareNoError;
    }
    /*
     * 1 回の IO がリング全体より大きいと、自分自身のデータを上書きしてしまう。
     * HAL の最大 IO バッファはこれよりずっと小さいので通常は起こらないが、
     * 防御的に打ち切る（その場合、超えた分は処理しない）。
     */
    const UInt32 frames = (inIOBufferFrameSize > kMEQ_RingBufferFrames) ? kMEQ_RingBufferFrames
                                                                       : inIOBufferFrameSize;
    MEQDevice* d = &gMEQ.devices[index];
    const UInt32 channels = gMEQ.channelCount;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix &&
        inStreamObjectID == MEQ_OutputStreamID(index)) {
        /* 出力（全クライアントのミックス済み）を出力サンプル時刻の位置へ書き込む。 */
        const UInt64 start = MEQ_RingFrameIndex(inIOCycleInfo->mOutputTime.mSampleTime);
        MEQ_RingWrite(d->ring, channels, start, (const Float32*)ioMainBuffer, frames);
    } else if (inOperationID == kAudioServerPlugInIOOperationReadInput &&
               inStreamObjectID == MEQ_InputStreamID(index)) {
        /* 入力サンプル時刻の位置から読み出す。同じサンプル時刻に書かれた音が返る。 */
        const UInt64 start = MEQ_RingFrameIndex(inIOCycleInfo->mInputTime.mSampleTime);
        MEQ_RingReadAndClear(d->ring, channels, start, (Float32*)ioMainBuffer, frames);
    } else if (inStreamObjectID != MEQ_OutputStreamID(index) && inStreamObjectID != MEQ_InputStreamID(index)) {
        return kAudioHardwareBadObjectError;
    }
    /* それ以外の操作（WillDoIOOperation で false を返したもの）は何もしない。 */
    return kAudioHardwareNoError;
}

static OSStatus MEQ_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                   UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                   const AudioServerPlugInIOCycleInfo* inIOCycleInfo) CA_REALTIME_API
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gMEQDriverRef || MEQ_ResolveObject(inDeviceObjectID, NULL) != kMEQ_Kind_Device) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

/* ------------------------------------------------------------------------- */
/* vtable とファクトリ                                                         */
/* ------------------------------------------------------------------------- */

static AudioServerPlugInDriverInterface gMEQInterface = {
    NULL,                                    /* _reserved（COM の慣習で NULL） */
    MEQ_QueryInterface,
    MEQ_AddRef,
    MEQ_Release,
    MEQ_Initialize,
    MEQ_CreateDevice,
    MEQ_DestroyDevice,
    MEQ_AddDeviceClient,
    MEQ_RemoveDeviceClient,
    MEQ_PerformDeviceConfigurationChange,
    MEQ_AbortDeviceConfigurationChange,
    MEQ_HasProperty,
    MEQ_IsPropertySettable,
    MEQ_GetPropertyDataSize,
    MEQ_GetPropertyData,
    MEQ_SetPropertyData,
    MEQ_StartIO,
    MEQ_StopIO,
    MEQ_GetZeroTimeStamp,
    MEQ_WillDoIOOperation,
    MEQ_BeginIOOperation,
    MEQ_DoIOOperation,
    MEQ_EndIOOperation
};

/*
 * CFPlugIn のファクトリ関数。Info.plist の CFPlugInFactories から名前で参照される。
 *
 * 入力: 要求された型の UUID。AudioServerPlugIn 型（kAudioServerPlugInTypeUUID）
 *       以外は NULL を返す（CFPlugIn の約束）。
 * 出力: ドライバ参照（AudioServerPlugInDriverRef）。シングルトンを返す。
 */
__attribute__((visibility("default")))
void* MultiEQDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

void* MultiEQDriver_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)
{
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL || !CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    dispatch_once_f(&sMEQConfigureOnce, NULL, MEQ_Configure);
    /* ファクトリが返す参照は +1 されている必要がある（呼び出し側が Release する）。 */
    atomic_fetch_add(&gMEQ.refCount, 1u);
    return gMEQDriverRef;
}
