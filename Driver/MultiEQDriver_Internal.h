/*
 * MultiEQDriver_Internal.h
 *
 * MultiEQ 仮想ループバックドライバ（AudioServerPlugIn / HAL plug-in）の内部共有定義。
 *
 * このヘッダは MultiEQDriver.c（ライフサイクル・IO・ファクトリ）と
 * MultiEQProperties.c（プロパティ処理）の間で共有する状態と定数を宣言する。
 * 外部（coreaudiod）に公開するシンボルは MultiEQDriver_Create のみで、
 * それ以外はすべて hidden visibility とする（ビルド時に -fvisibility=hidden）。
 */
#ifndef MULTIEQ_DRIVER_INTERNAL_H
#define MULTIEQ_DRIVER_INTERNAL_H

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>

/* ------------------------------------------------------------------------- */
/* 識別子・文字列                                                             */
/* ------------------------------------------------------------------------- */

/* Info.plist の CFBundleIdentifier と一致させる。設定値の読み出しに使う。 */
#define kMEQ_BundleID            "ws.kazu.multieq.driver"
/* Info.plist で台数・チャンネル数を指定するキー。 */
#define kMEQ_PlistKeyDeviceCount  "MultiEQDeviceCount"
#define kMEQ_PlistKeyChannelCount "MultiEQChannelCount"
/*
 * バンドルを識別子で引けなかった場合（= coreaudiod 以外から dlopen された
 * テストハーネス等）に限って参照する環境変数。coreaudiod 上では
 * バンドルは必ず見つかるため、実運用でこの環境変数が効くことはない。
 */
#define kMEQ_EnvDeviceCount       "MULTIEQ_DRIVER_DEVICE_COUNT"
#define kMEQ_EnvChannelCount      "MULTIEQ_DRIVER_CHANNEL_COUNT"

#define kMEQ_Manufacturer        "multi-eq"
#define kMEQ_DeviceNamePrefix    "MultiEQ Virtual"
#define kMEQ_DeviceUIDPrefix     "ws.kazu.multieq.virtual."
#define kMEQ_ModelUID            "ws.kazu.multieq.virtual.model"

/* ------------------------------------------------------------------------- */
/* 数値定数                                                                   */
/* ------------------------------------------------------------------------- */

enum {
    /* プラグインオブジェクトの ID は API で 1 に固定されている。 */
    kMEQ_ObjectID_PlugIn     = kAudioObjectPlugInObject,
    /*
     * デバイス k（0 始まり）のオブジェクト ID は base = 2 + k * 8。
     * base+1 が入力ストリーム、base+2 が出力ストリーム。
     * 8 刻みにしているのは、将来 volume/mute コントロールを追加しても
     * 既存の ID を変えずに済むよう余白を残すため。
     * ID を決定的にしておくと、coreaudiod の再起動を跨いでも同じ ID になり、
     * デバッグが容易になる（クライアントは通常 UID で識別するので必須ではない）。
     */
    kMEQ_DeviceIDBase        = 2,
    kMEQ_DeviceIDStride      = 8,
    kMEQ_InputStreamOffset   = 1,
    kMEQ_OutputStreamOffset  = 2
};

#define kMEQ_MinDevices          1u
#define kMEQ_MaxDevices          16u
#define kMEQ_DefaultDeviceCount  2u
#define kMEQ_MinChannels         2u
#define kMEQ_MaxChannels         16u
#define kMEQ_DefaultChannelCount 2u

/*
 * リングバッファのフレーム数。入力側の読み出し位置は出力側の書き込み位置より
 * 「safety offset + IO バッファ長」程度だけ遅れるだけなので、HAL の最大 IO
 * バッファ長（通常 4096〜8192 フレーム程度）を十分に上回っていればよい。
 * 2 の冪にしておくと剰余計算が分かりやすい（実装はビットマスクを使う）。
 */
#define kMEQ_RingBufferFrames    65536u
/*
 * ゼロタイムスタンプの周期（フレーム）。HAL はこの周期ごとに
 * GetZeroTimeStamp を呼んで時刻とサンプル時刻の対応を取り直す。
 * NullAudio / BlackHole と同様の値を採用する。
 */
#define kMEQ_ZeroTimeStampPeriod 16384u
#define kMEQ_DefaultSampleRate   48000.0
#define kMEQ_BytesPerSample      ((UInt32)sizeof(Float32))

/* 対応するサンプルレートの一覧（定義は MultiEQDriver.c）。 */
extern const Float64 kMEQ_SupportedSampleRates[];
extern const UInt32  kMEQ_SupportedSampleRateCount;

/* ------------------------------------------------------------------------- */
/* 状態                                                                       */
/* ------------------------------------------------------------------------- */

/*
 * デバイス 1 台分の状態。
 *
 * IO スレッド（実時間スレッド）から触る値は _Atomic にして、IO 経路で
 * ロックを取らずに済むようにしている。ioRunningCount のように非 IO 経路
 * （StartIO / StopIO）でのみ触る値は os_unfair_lock で保護する。
 */
typedef struct {
    /* 非 IO 経路用のロック。IO 経路（GetZeroTimeStamp / DoIOOperation）では取らない。 */
    os_unfair_lock      lock;
    /* StartIO の呼び出し回数 - StopIO の回数。0 → 1 で IO を開始する。lock で保護。 */
    UInt32              ioRunningCount;

    /* 現在の公称サンプルレート。PerformDeviceConfigurationChange でのみ変わる。 */
    _Atomic(Float64)    sampleRate;
    /* 1 フレームあたりの host tick 数（mach_absolute_time の単位）。 */
    _Atomic(Float64)    hostTicksPerFrame;
    /* IO 開始時の mach_absolute_time。ゼロタイムスタンプの起点。 */
    _Atomic(UInt64)     anchorHostTime;
    /* 起点からいくつ周期が進んだか。GetZeroTimeStamp（IO スレッド）だけが更新する。 */
    _Atomic(UInt64)     numberTimeStamps;
    /* ストリームの IsActive。HAL が設定してくる。IO 経路では参照しない。 */
    _Atomic(UInt32)     inputStreamActive;
    _Atomic(UInt32)     outputStreamActive;

    /*
     * ループバック用リングバッファ。kMEQ_RingBufferFrames * channelCount 個の
     * Float32（インターリーブ）。ファクトリ呼び出し時に一度だけ確保し、
     * プロセス終了まで解放しない（HAL プラグインはアンロードされないため）。
     */
    Float32*            ring;
} MEQDevice;

/* ドライバ全体の状態。シングルトン。 */
typedef struct {
    AudioServerPlugInHostRef host;
    /* 以下はファクトリ呼び出し時に一度だけ決まり、以後変わらない。 */
    UInt32              deviceCount;
    UInt32              channelCount;
    /* 1 秒あたりの host tick 数。mach_timebase_info から算出する。 */
    Float64             hostTicksPerSecond;
    bool                configured;
    /* AddRef / Release の参照カウント。 */
    _Atomic(UInt32)     refCount;
    MEQDevice           devices[kMEQ_MaxDevices];
} MEQState;

extern MEQState gMEQ;

/* ------------------------------------------------------------------------- */
/* オブジェクト ID の解決                                                      */
/* ------------------------------------------------------------------------- */

typedef enum {
    kMEQ_Kind_Unknown = 0,
    kMEQ_Kind_PlugIn,
    kMEQ_Kind_Device,
    kMEQ_Kind_InputStream,
    kMEQ_Kind_OutputStream
} MEQObjectKind;

/*
 * オブジェクト ID を種別とデバイス番号（0 始まり）に解決する。
 * 存在しない ID なら kMEQ_Kind_Unknown を返す。outDeviceIndex は NULL 可。
 */
MEQObjectKind MEQ_ResolveObject(AudioObjectID inObjectID, UInt32* outDeviceIndex)
    __attribute__((visibility("hidden")));

static inline AudioObjectID MEQ_DeviceObjectID(UInt32 inDeviceIndex)
{
    return (AudioObjectID)(kMEQ_DeviceIDBase + inDeviceIndex * kMEQ_DeviceIDStride);
}
static inline AudioObjectID MEQ_InputStreamID(UInt32 inDeviceIndex)
{
    return MEQ_DeviceObjectID(inDeviceIndex) + kMEQ_InputStreamOffset;
}
static inline AudioObjectID MEQ_OutputStreamID(UInt32 inDeviceIndex)
{
    return MEQ_DeviceObjectID(inDeviceIndex) + kMEQ_OutputStreamOffset;
}

/* サンプルレートが対応一覧に含まれるか。 */
bool MEQ_IsSupportedSampleRate(Float64 inRate) __attribute__((visibility("hidden")));

/*
 * サンプルレート変更を host に要求する（非同期）。
 * HAL のロックを保持した文脈から RequestDeviceConfigurationChange を直接
 * 呼ぶとデッドロックし得るため、NullAudio と同様に別スレッドへ逃がす。
 */
OSStatus MEQ_RequestSampleRateChange(UInt32 inDeviceIndex, Float64 inRate)
    __attribute__((visibility("hidden")));

/* ------------------------------------------------------------------------- */
/* プロパティ処理（MultiEQProperties.c）                                       */
/* ------------------------------------------------------------------------- */

Boolean  MEQ_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                         pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress)
    __attribute__((visibility("hidden")));
OSStatus MEQ_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                Boolean* outIsSettable)
    __attribute__((visibility("hidden")));
OSStatus MEQ_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                 pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                 UInt32 inQualifierDataSize, const void* inQualifierData,
                                 UInt32* outDataSize)
    __attribute__((visibility("hidden")));
OSStatus MEQ_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                             pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                             UInt32 inQualifierDataSize, const void* inQualifierData,
                             UInt32 inDataSize, UInt32* outDataSize, void* outData)
    __attribute__((visibility("hidden")));
OSStatus MEQ_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                             pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                             UInt32 inQualifierDataSize, const void* inQualifierData,
                             UInt32 inDataSize, const void* inData)
    __attribute__((visibility("hidden")));

#endif /* MULTIEQ_DRIVER_INTERNAL_H */
