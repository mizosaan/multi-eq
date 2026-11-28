/*
 * MultiEQDriverTest.c
 *
 * MultiEQDriver.driver の単体テストハーネス。coreaudiod に読み込ませずに、
 * テストプロセス内でドライバを直接読み込み、偽の host を渡して vtable を叩く。
 *
 * 使い方:
 *   MultiEQDriverTest <bundle のパス> <期待する台数> [dlopen|cfbundle]
 *
 *   dlopen   : 実行ファイルを dlopen する。<パス> が .driver ディレクトリなら
 *              Contents/MacOS/MultiEQDriver を開く。この場合も CoreFoundation は
 *              読み込み済みイメージから所属バンドルを辿れるので、Info.plist が読まれる。
 *              <パス> にバンドル外へコピーした実行ファイルを渡すと、ドライバは
 *              CFBundleGetBundleWithIdentifier で自分を引けず、環境変数
 *              MULTIEQ_DRIVER_DEVICE_COUNT（無ければ既定の 2）を使う。
 *              ＝「バンドルが見つからない時のフォールバック経路」の検証。
 *   cfbundle : CFBundleCreate + CFBundleLoadExecutable で読み込む。CFBundle に
 *              登録されるので、ドライバは Info.plist の MultiEQDeviceCount を読む。
 *              ＝ coreaudiod 上と同じ「plist から読む経路」の検証。
 *
 * 検証内容:
 *   - ファクトリ / QueryInterface / Initialize
 *   - プラグインのデバイス一覧の台数、各デバイスの名前・UID・UID→ID 変換
 *   - スコープ別ストリーム一覧、ストリーム形式・利用可能形式
 *   - サイズ不足・不正オブジェクト・未知プロパティのエラー
 *   - サンプルレート変更（RequestDeviceConfigurationChange → Perform）
 *   - StartIO → WriteMix → ReadInput でのループバック（リング境界の巡回を含む）、
 *     読み出し後のクリア、デバイス間の独立性、StopIO
 *
 * 失敗が 1 つでもあれば終了コード 1 を返す。
 */
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

typedef void* (*FactoryFn)(CFAllocatorRef, CFUUIDRef);

static int sFailures = 0;
static int sChecks = 0;

#define CHECK(cond, ...)                                              \
    do {                                                              \
        ++sChecks;                                                    \
        if (!(cond)) {                                                \
            ++sFailures;                                              \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);      \
            fprintf(stderr, __VA_ARGS__);                             \
            fprintf(stderr, "\n");                                    \
        }                                                             \
    } while (0)

/* ------------------------------------------------------------------------- */
/* 偽の host                                                                 */
/* ------------------------------------------------------------------------- */

/* ドライバから要求された構成変更を記録し、メインスレッドへ知らせる。 */
static dispatch_semaphore_t sConfigRequested;
static AudioObjectID sRequestedDevice = 0;
static UInt64 sRequestedAction = 0;
static int sPropertiesChangedCount = 0;

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef inHost, AudioObjectID inObjectID,
                                       UInt32 inNumberAddresses, const AudioObjectPropertyAddress* inAddresses)
{
    (void)inHost; (void)inObjectID; (void)inNumberAddresses; (void)inAddresses;
    ++sPropertiesChangedCount;
    return kAudioHardwareNoError;
}

static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef* outData)
{
    (void)inHost; (void)inKey;
    *outData = NULL;
    return kAudioHardwareNoError;
}

static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef inData)
{
    (void)inHost; (void)inKey; (void)inData;
    return kAudioHardwareNoError;
}

static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey)
{
    (void)inHost; (void)inKey;
    return kAudioHardwareNoError;
}

static OSStatus Host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef inHost, AudioObjectID inDeviceObjectID,
                                                      UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inHost; (void)inChangeInfo;
    sRequestedDevice = inDeviceObjectID;
    sRequestedAction = inChangeAction;
    dispatch_semaphore_signal(sConfigRequested);
    return kAudioHardwareNoError;
}

static AudioServerPlugInHostInterface sHost = {
    Host_PropertiesChanged,
    Host_CopyFromStorage,
    Host_WriteToStorage,
    Host_DeleteFromStorage,
    Host_RequestDeviceConfigurationChange
};

/* ------------------------------------------------------------------------- */
/* ヘルパ                                                                     */
/* ------------------------------------------------------------------------- */

static AudioServerPlugInDriverRef sDriver;

static AudioObjectPropertyAddress Addr(AudioObjectPropertySelector sel, AudioObjectPropertyScope scope)
{
    AudioObjectPropertyAddress a = { sel, scope, kAudioObjectPropertyElementMain };
    return a;
}

static OSStatus GetData(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope,
                        UInt32 size, void* data, UInt32* outSize)
{
    AudioObjectPropertyAddress a = Addr(sel, scope);
    UInt32 dummy = 0;
    return (*sDriver)->GetPropertyData(sDriver, obj, 0, &a, 0, NULL, size, outSize ? outSize : &dummy, data);
}

static UInt32 GetU32(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope)
{
    UInt32 v = 0xDEADBEEF;
    OSStatus s = GetData(obj, sel, scope, sizeof(v), &v, NULL);
    CHECK(s == 0, "GetU32 obj=%u sel='%.4s' status=%d", obj, (const char*)&sel, (int)s);
    return v;
}

/* CFString のプロパティを C 文字列で取り出し、CFString は解放する。 */
static void GetString(AudioObjectID obj, AudioObjectPropertySelector sel, char* buf, size_t bufSize)
{
    CFStringRef s = NULL;
    UInt32 outSize = 0;
    OSStatus st = GetData(obj, sel, kAudioObjectPropertyScopeGlobal, sizeof(s), &s, &outSize);
    buf[0] = '\0';
    CHECK(st == 0 && s != NULL && outSize == sizeof(s), "GetString obj=%u status=%d", obj, (int)st);
    if (s != NULL) {
        CFStringGetCString(s, buf, (CFIndex)bufSize, kCFStringEncodingUTF8);
        CFRelease(s);
    }
}

static Float64 GetRate(AudioObjectID dev)
{
    Float64 r = 0;
    CHECK(GetData(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, sizeof(r), &r, NULL) == 0,
          "get nominal rate");
    return r;
}

/* 偽の IO サイクル情報を作り、WriteMix → ReadInput を行う。 */
static OSStatus DoIO(AudioObjectID dev, AudioObjectID stream, UInt32 op, Float64 sampleTime, UInt32 frames, Float32* buf)
{
    AudioServerPlugInIOCycleInfo info;
    memset(&info, 0, sizeof(info));
    info.mIOCycleCounter = 1;
    info.mNominalIOBufferFrameSize = frames;
    info.mInputTime.mSampleTime = sampleTime;
    info.mOutputTime.mSampleTime = sampleTime;
    info.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    info.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    OSStatus s = (*sDriver)->BeginIOOperation(sDriver, dev, 0, op, frames, &info);
    if (s != 0) {
        return s;
    }
    s = (*sDriver)->DoIOOperation(sDriver, dev, stream, 0, op, frames, &info, buf, NULL);
    if (s != 0) {
        return s;
    }
    return (*sDriver)->EndIOOperation(sDriver, dev, 0, op, frames, &info);
}

/* ------------------------------------------------------------------------- */
/* テスト本体                                                                 */
/* ------------------------------------------------------------------------- */

static void TestPlugIn(UInt32 expectedCount, AudioObjectID* devices, UInt32* outCount)
{
    UInt32 size = 0;
    AudioObjectPropertyAddress a = Addr(kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal);
    CHECK((*sDriver)->HasProperty(sDriver, kAudioObjectPlugInObject, 0, &a), "plugin has DeviceList");
    CHECK((*sDriver)->GetPropertyDataSize(sDriver, kAudioObjectPlugInObject, 0, &a, 0, NULL, &size) == 0, "size");
    const UInt32 n = size / sizeof(AudioObjectID);
    CHECK(n == expectedCount, "device count: got %u expected %u", n, expectedCount);
    UInt32 outSize = 0;
    CHECK(GetData(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal,
                  16 * sizeof(AudioObjectID), devices, &outSize) == 0, "get device list");
    *outCount = outSize / sizeof(AudioObjectID);
    printf("  plugin: %u devices:", *outCount);
    for (UInt32 i = 0; i < *outCount; ++i) {
        printf(" %u", devices[i]);
    }
    printf("\n");
    CHECK(GetU32(kAudioObjectPlugInObject, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal) ==
          kAudioPlugInClassID, "plugin class");

    /* 未知 UID は kAudioObjectUnknown。 */
    CFStringRef bogus = CFSTR("no.such.uid");
    AudioObjectID found = 123;
    a = Addr(kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal);
    CHECK((*sDriver)->GetPropertyData(sDriver, kAudioObjectPlugInObject, 0, &a, sizeof(bogus), &bogus,
                                      sizeof(found), &outSize, &found) == 0 && found == kAudioObjectUnknown,
          "translate unknown uid");
    /* 修飾子無しはサイズエラー。 */
    CHECK((*sDriver)->GetPropertyData(sDriver, kAudioObjectPlugInObject, 0, &a, 0, NULL, sizeof(found), &outSize,
                                      &found) == kAudioHardwareBadPropertySizeError, "translate without qualifier");
}

static void TestDevice(UInt32 i, AudioObjectID dev)
{
    char name[128], uid[128], expected[128];
    GetString(dev, kAudioObjectPropertyName, name, sizeof(name));
    GetString(dev, kAudioDevicePropertyDeviceUID, uid, sizeof(uid));
    printf("  device %u: id=%u name=\"%s\" uid=\"%s\"\n", i + 1, dev, name, uid);
    snprintf(expected, sizeof(expected), "MultiEQ Virtual %u", i + 1);
    CHECK(strcmp(name, expected) == 0, "name %s", name);
    snprintf(expected, sizeof(expected), "ws.kazu.multieq.virtual.%u", i + 1);
    CHECK(strcmp(uid, expected) == 0, "uid %s", uid);

    /* UID → ID の往復。 */
    CFStringRef cfuid = CFStringCreateWithCString(NULL, uid, kCFStringEncodingUTF8);
    AudioObjectID found = 0;
    UInt32 outSize = 0;
    AudioObjectPropertyAddress a = Addr(kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal);
    CHECK((*sDriver)->GetPropertyData(sDriver, kAudioObjectPlugInObject, 0, &a, sizeof(cfuid), &cfuid,
                                      sizeof(found), &outSize, &found) == 0 && found == dev, "translate uid");
    CFRelease(cfuid);

    CHECK(GetU32(dev, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal) == kAudioDeviceClassID, "class");
    CHECK(GetU32(dev, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) ==
          kAudioDeviceTransportTypeVirtual, "transport");
    CHECK(GetU32(dev, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal) == 1, "alive");
    CHECK(GetU32(dev, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 0, "not running");
    CHECK(GetU32(dev, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) == 1, "default in");
    CHECK(GetU32(dev, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) == 1, "default out");
    CHECK(GetU32(dev, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput) == 1, "sys out");
    CHECK(GetU32(dev, kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal) == 16384, "period");
    CHECK(GetU32(dev, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) == 0, "hidden");

    /* スコープ別ストリーム。 */
    AudioObjectID streams[4] = { 0 };
    CHECK(GetData(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal, sizeof(streams), streams,
                  &outSize) == 0 && outSize == 2 * sizeof(AudioObjectID), "global streams");
    CHECK(streams[0] == dev + 1 && streams[1] == dev + 2, "stream ids %u %u", streams[0], streams[1]);
    CHECK(GetData(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, sizeof(streams), streams,
                  &outSize) == 0 && outSize == sizeof(AudioObjectID) && streams[0] == dev + 1, "input streams");
    CHECK(GetData(dev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, sizeof(streams), streams,
                  &outSize) == 0 && outSize == sizeof(AudioObjectID) && streams[0] == dev + 2, "output streams");
    CHECK(GetU32(dev + 1, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal) == 1, "input direction");
    CHECK(GetU32(dev + 2, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal) == 0, "output direction");

    /* 形式。 */
    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    CHECK(GetData(dev + 2, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, sizeof(f), &f,
                  &outSize) == 0, "virtual format");
    CHECK(f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags == kAudioFormatFlagsNativeFloatPacked &&
          f.mChannelsPerFrame == 2 && f.mBitsPerChannel == 32 && f.mBytesPerFrame == 8 && f.mSampleRate == 48000.0,
          "format fields rate=%g ch=%u", f.mSampleRate, f.mChannelsPerFrame);
    AudioStreamRangedDescription formats[8];
    CHECK(GetData(dev + 1, kAudioStreamPropertyAvailablePhysicalFormats, kAudioObjectPropertyScopeGlobal,
                  sizeof(formats), formats, &outSize) == 0 && outSize == 4 * sizeof(AudioStreamRangedDescription),
          "available formats");
    if (i == 0) {
        printf("  stream format: %.0f Hz, %u ch, %u bits float, %u bytes/frame; available rates:",
               f.mSampleRate, f.mChannelsPerFrame, f.mBitsPerChannel, f.mBytesPerFrame);
        for (UInt32 k = 0; k < outSize / sizeof(AudioStreamRangedDescription); ++k) {
            printf(" %.0f", formats[k].mFormat.mSampleRate);
        }
        printf("\n");
    }

    /* 推奨ステレオチャンネルとレイアウト。 */
    UInt32 stereo[2] = { 0, 0 };
    CHECK(GetData(dev, kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput,
                  sizeof(stereo), stereo, &outSize) == 0 && stereo[0] == 1 && stereo[1] == 2, "stereo pair");
    UInt8 layoutBuf[256];
    CHECK(GetData(dev, kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput,
                  sizeof(layoutBuf), layoutBuf, &outSize) == 0 &&
          ((AudioChannelLayout*)layoutBuf)->mNumberChannelDescriptions == 2, "layout");

    /* エラー系。 */
    Float64 tiny = 0;
    CHECK(GetData(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 2, &tiny, &outSize) ==
          kAudioHardwareBadPropertySizeError, "bad size");
    UInt32 junk = 0;
    CHECK(GetData(dev, 'zzzz', kAudioObjectPropertyScopeGlobal, sizeof(junk), &junk, &outSize) ==
          kAudioHardwareUnknownPropertyError, "unknown property");
    CHECK(GetData(dev + 5, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, sizeof(junk), &junk,
                  &outSize) == kAudioHardwareBadObjectError, "reserved id is bad object");

    Boolean settable = false;
    AudioObjectPropertyAddress a2 = Addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    CHECK((*sDriver)->IsPropertySettable(sDriver, dev, 0, &a2, &settable) == 0 && settable, "rate settable");
    a2 = Addr(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal);
    CHECK((*sDriver)->IsPropertySettable(sDriver, dev, 0, &a2, &settable) == 0 && !settable, "name not settable");
}

static void TestSampleRateChange(AudioObjectID dev)
{
    AudioObjectPropertyAddress a = Addr(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    Float64 bad = 12345.0;
    CHECK((*sDriver)->SetPropertyData(sDriver, dev, 0, &a, 0, NULL, sizeof(bad), &bad) != 0, "reject bad rate");
    UInt32 shortSize = 4;
    CHECK((*sDriver)->SetPropertyData(sDriver, dev, 0, &a, 0, NULL, shortSize, &bad) ==
          kAudioHardwareBadPropertySizeError, "reject bad set size");

    Float64 rate = 44100.0;
    CHECK((*sDriver)->SetPropertyData(sDriver, dev, 0, &a, 0, NULL, sizeof(rate), &rate) == 0, "set rate");
    /* ドライバは別スレッドから host に要求してくる。最大 2 秒待つ。 */
    const long waited = dispatch_semaphore_wait(sConfigRequested, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    CHECK(waited == 0, "config change requested");
    CHECK(sRequestedDevice == dev && sRequestedAction == 44100, "request dev=%u action=%llu", sRequestedDevice,
          (unsigned long long)sRequestedAction);
    CHECK((*sDriver)->PerformDeviceConfigurationChange(sDriver, sRequestedDevice, sRequestedAction, NULL) == 0,
          "perform");
    CHECK(GetRate(dev) == 44100.0, "rate now %g", GetRate(dev));
    printf("  sample rate change on device %u: 48000 -> %.0f OK\n", dev, GetRate(dev));

    /* 元に戻す。 */
    rate = 48000.0;
    CHECK((*sDriver)->SetPropertyData(sDriver, dev, 0, &a, 0, NULL, sizeof(rate), &rate) == 0, "set rate back");
    CHECK(dispatch_semaphore_wait(sConfigRequested, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0, "req2");
    CHECK((*sDriver)->PerformDeviceConfigurationChange(sDriver, sRequestedDevice, sRequestedAction, NULL) == 0, "perf2");
    CHECK(GetRate(dev) == 48000.0, "rate back");
}

/* 1 ケース分のループバック検証。startTime から frames フレームを書いて読む。 */
static void LoopbackCase(AudioObjectID dev, Float64 startTime, UInt32 frames, float seed)
{
    const UInt32 ch = 2;
    Float32* out = calloc(frames * ch, sizeof(Float32));
    Float32* in = calloc(frames * ch, sizeof(Float32));
    for (UInt32 k = 0; k < frames * ch; ++k) {
        out[k] = seed + (Float32)k * 0.001f;
    }
    CHECK(DoIO(dev, dev + 2, kAudioServerPlugInIOOperationWriteMix, startTime, frames, out) == 0, "writemix");
    CHECK(DoIO(dev, dev + 1, kAudioServerPlugInIOOperationReadInput, startTime, frames, in) == 0, "readinput");
    CHECK(memcmp(out, in, frames * ch * sizeof(Float32)) == 0, "loopback data mismatch at t=%g", startTime);

    /* 読み出し後はクリアされ、同じ位置を再度読むと無音になる。 */
    memset(in, 0x7f, frames * ch * sizeof(Float32));
    CHECK(DoIO(dev, dev + 1, kAudioServerPlugInIOOperationReadInput, startTime, frames, in) == 0, "re-read");
    int allZero = 1;
    for (UInt32 k = 0; k < frames * ch; ++k) {
        if (in[k] != 0.0f) {
            allZero = 0;
            break;
        }
    }
    CHECK(allZero, "ring not cleared after read at t=%g", startTime);
    free(out);
    free(in);
}

static void TestIO(AudioObjectID* devices, UInt32 count)
{
    const AudioObjectID dev = devices[0];
    Boolean willDo = false, inPlace = false;
    CHECK((*sDriver)->WillDoIOOperation(sDriver, dev, 0, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace) == 0 &&
          willDo && inPlace, "will do writemix");
    CHECK((*sDriver)->WillDoIOOperation(sDriver, dev, 0, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace) == 0 &&
          willDo, "will do readinput");
    CHECK((*sDriver)->WillDoIOOperation(sDriver, dev, 0, kAudioServerPlugInIOOperationProcessOutput, &willDo,
                                        &inPlace) == 0 && !willDo, "won't do process output");

    CHECK((*sDriver)->StartIO(sDriver, dev, 1) == 0, "start io");
    CHECK(GetU32(dev, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 1, "running");

    Float64 st = -1;
    UInt64 ht = 0, seed = 0;
    CHECK((*sDriver)->GetZeroTimeStamp(sDriver, dev, 1, &st, &ht, &seed) == 0 && st == 0 && ht > 0 && seed == 1,
          "zero timestamp st=%g ht=%llu", st, (unsigned long long)ht);

    LoopbackCase(dev, 1000.0, 512, 0.25f);
    /* リング末尾（65536 フレーム）を跨ぐケース。 */
    LoopbackCase(dev, 65536.0 - 100.0, 512, -0.5f);
    /* リング 1 周以上先のサンプル時刻（剰余が正しく取れるか）。 */
    LoopbackCase(dev, 3.0 * 65536.0 + 77.0, 256, 0.75f);
    printf("  loopback on device %u: WriteMix -> ReadInput matched (incl. ring wrap), cleared after read\n", dev);

    /* デバイス間の独立性: デバイス 1 に書いたものはデバイス 2 からは読めない。 */
    if (count >= 2) {
        const AudioObjectID dev2 = devices[1];
        CHECK((*sDriver)->StartIO(sDriver, dev2, 1) == 0, "start io dev2");
        Float32 out[64 * 2], in[64 * 2];
        for (int k = 0; k < 128; ++k) {
            out[k] = 1.0f;
        }
        CHECK(DoIO(dev, dev + 2, kAudioServerPlugInIOOperationWriteMix, 5000.0, 64, out) == 0, "dev1 write");
        memset(in, 0x7f, sizeof(in));
        CHECK(DoIO(dev2, dev2 + 1, kAudioServerPlugInIOOperationReadInput, 5000.0, 64, in) == 0, "dev2 read");
        int allZero = 1;
        for (int k = 0; k < 128; ++k) {
            if (in[k] != 0.0f) {
                allZero = 0;
            }
        }
        CHECK(allZero, "device isolation");
        /* 他デバイスのストリーム ID を渡すとエラー。 */
        CHECK(DoIO(dev, dev2 + 1, kAudioServerPlugInIOOperationReadInput, 0, 64, in) == kAudioHardwareBadObjectError,
              "foreign stream rejected");
        CHECK((*sDriver)->StopIO(sDriver, dev2, 1) == 0, "stop io dev2");
        printf("  isolation: device %u output does not leak into device %u input\n", dev, dev2);
    }

    CHECK((*sDriver)->StopIO(sDriver, dev, 1) == 0, "stop io");
    CHECK(GetU32(dev, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 0, "stopped");
    CHECK((*sDriver)->StopIO(sDriver, dev, 1) != 0, "unbalanced stop rejected");
}

/* ------------------------------------------------------------------------- */

static FactoryFn LoadFactory(const char* bundlePath, const char* mode)
{
    if (strcmp(mode, "cfbundle") == 0) {
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)bundlePath,
                                                               (CFIndex)strlen(bundlePath), true);
        CFBundleRef bundle = url ? CFBundleCreate(NULL, url) : NULL;
        if (url) {
            CFRelease(url);
        }
        if (bundle == NULL || !CFBundleLoadExecutable(bundle)) {
            fprintf(stderr, "cannot load bundle %s\n", bundlePath);
            return NULL;
        }
        /* bundle は意図的に解放しない（読み込んだまま使い続けるため）。 */
        return (FactoryFn)CFBundleGetFunctionPointerForName(bundle, CFSTR("MultiEQDriver_Create"));
    }
    /*
     * ディレクトリ（.driver バンドル）なら中の実行ファイルを、ファイルならそれ自体を
     * dlopen する。注意: バンドル内の実行ファイルを dlopen した場合でも、CoreFoundation
     * は読み込み済みイメージからバンドルを辿れるため、ドライバは Info.plist を読める。
     * 環境変数フォールバックを検証するには、バンドル外にコピーした実行ファイルを渡す。
     */
    char path[4096];
    struct stat st;
    if (stat(bundlePath, &st) == 0 && S_ISDIR(st.st_mode)) {
        snprintf(path, sizeof(path), "%s/Contents/MacOS/MultiEQDriver", bundlePath);
    } else {
        snprintf(path, sizeof(path), "%s", bundlePath);
    }
    void* h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (h == NULL) {
        fprintf(stderr, "dlopen failed: %s\n", dlerror());
        return NULL;
    }
    return (FactoryFn)dlsym(h, "MultiEQDriver_Create");
}

int main(int argc, char** argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: %s <MultiEQDriver.driver | 実行ファイル> <expected-count> [dlopen|cfbundle]\n", argv[0]);
        return 2;
    }
    const char* bundlePath = argv[1];
    const UInt32 expectedCount = (UInt32)strtoul(argv[2], NULL, 10);
    const char* mode = (argc > 3) ? argv[3] : "dlopen";
    printf("MultiEQDriverTest: mode=%s expected devices=%u\n", mode, expectedCount);

    sConfigRequested = dispatch_semaphore_create(0);
    FactoryFn create = LoadFactory(bundlePath, mode);
    if (create == NULL) {
        fprintf(stderr, "MultiEQDriver_Create not found\n");
        return 1;
    }

    /* 違う型の UUID では NULL が返ること。 */
    CHECK(create(NULL, kAudioServerPlugInDriverInterfaceUUID) == NULL, "factory rejects wrong type");
    AudioServerPlugInDriverRef ref = (AudioServerPlugInDriverRef)create(NULL, kAudioServerPlugInTypeUUID);
    if (ref == NULL) {
        fprintf(stderr, "factory returned NULL\n");
        return 1;
    }
    /* QueryInterface 経由で正式なインターフェイスを得る（HAL と同じ手順）。 */
    void* iface = NULL;
    HRESULT hr = (*ref)->QueryInterface(ref, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &iface);
    CHECK(hr == S_OK && iface == ref, "QueryInterface");
    sDriver = (AudioServerPlugInDriverRef)iface;
    (*sDriver)->Release(sDriver);

    CHECK((*sDriver)->Initialize(sDriver, &sHost) == 0, "Initialize");
    {
        /* 動的生成は非対応であること（ダミーの引数で呼ぶ）。 */
        CFDictionaryRef desc = CFDictionaryCreate(NULL, NULL, NULL, 0, NULL, NULL);
        AudioServerPlugInClientInfo client = { 0, 0, true, NULL };
        AudioObjectID newID = 0;
        CHECK((*sDriver)->CreateDevice(sDriver, desc, &client, &newID) == kAudioHardwareUnsupportedOperationError,
              "CreateDevice");
        CFRelease(desc);
    }

    AudioObjectID devices[16];
    UInt32 count = 0;
    TestPlugIn(expectedCount, devices, &count);
    for (UInt32 i = 0; i < count; ++i) {
        TestDevice(i, devices[i]);
    }
    if (count > 0) {
        TestSampleRateChange(devices[count - 1]);
        TestIO(devices, count);
    }

    printf("%s: %d checks, %d failures\n", sFailures == 0 ? "PASS" : "FAIL", sChecks, sFailures);
    return sFailures == 0 ? 0 : 1;
}
