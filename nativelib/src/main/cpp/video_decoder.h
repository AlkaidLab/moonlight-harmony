/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

/**
 * @file video_decoder.h
 * @brief HarmonyOS AVCodec 视频解码器
 * 
 * 使用 HarmonyOS 原生 AVCodec API 进行 H.264/HEVC 视频解码
 * 支持硬件加速解码到 Surface
 */

#ifndef VIDEO_DECODER_H
#define VIDEO_DECODER_H

#include <cstdint>
#include <array>
#include <mutex>
#include <shared_mutex>
#include <queue>
#include <thread>
#include <atomic>
#include <condition_variable>
#include <vector>
#include <multimedia/player_framework/native_avcodec_videodecoder.h>
#include <multimedia/player_framework/native_avcapability.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avformat.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <native_window/external_window.h>
#include <native_buffer/native_buffer.h>

#include "hdr_metadata_write_state.h"
#include "rolling_frame_rate.h"
#include "sync_output_wait.h"
#include "two_step_presentation_scheduler.h"

class NativeRender;
#include <hilog/log.h>

struct Smpte2086Metadata {
    float redX;
    float redY;
    float greenX;
    float greenY;
    float blueX;
    float blueY;
    float whiteX;
    float whiteY;
    float maxLuminance;
    float minLuminance;
    float maxContentLightLevel;
    float maxFrameAverageLightLevel;
};

/**
 * 视频帧类型
 */
enum class VideoFrameType {
    UNKNOWN = 0,
    I_FRAME = 1,    // 关键帧
    P_FRAME = 2,    // 预测帧
    B_FRAME = 3     // 双向预测帧
};

/**
 * 视频编码格式
 */
enum class VideoCodecType {
    H264 = 0,
    HEVC = 1,       // H.265
    AV1 = 2
};

/**
 * 颜色空间定义（与 moonlight-common-c 一致）
 */
enum class ColorSpace {
    REC_601 = 0,
    REC_709 = 1,
    REC_2020 = 2
};

/**
 * 颜色范围定义
 */
enum class ColorRange {
    LIMITED = 0,
    FULL = 1
};

/**
 * HDR 类型定义
 */
enum class HdrType {
    SDR = 0,        // 标准动态范围
    HDR10 = 1,      // HDR10 (PQ 传输特性)
    HLG = 2         // HLG (Hybrid Log-Gamma, ARIB STD-B67)
};

/**
 * 解码器工作模式
 */
enum class DecoderMode {
    ASYNC = 0,    // 异步模式：使用回调获取 buffer (默认，兼容性好)
    SYNC = 1      // 同步模式：主动轮询 buffer (API 20+，低延迟)
};

/**
 * 解码器配置
 */
struct VideoDecoderConfig {
    int width;
    int height;
    double fps;           // 帧率（支持小数，如 59.94）
    VideoCodecType codec;
    bool enableHdr;
    HdrType hdrType;      // HDR 类型
    ColorSpace colorSpace;
    ColorRange colorRange;
    int bufferCount;      // 解码队列深度 (0=自动，2-8=指定数量；同步模式下统一作用于软件队列和解码器缓冲请求)
    bool enableVsync;     // 启用垂直同步（使用 RenderOutputBufferAtTime）
    DecoderMode decoderMode;  // 解码器工作模式 (同步/异步)
    bool enableVrr;       // VRR (Variable Refresh Rate) 可变刷新率模式
                          // 启用后解码器输出将适配可变刷新率显示
                          // 注意：VRR 可能会丢帧以匹配屏幕刷新率，主要用于节能
};

/**
 * VSync 渲染模式
 */
enum class VsyncMode {
    OFF = 0,      // 关闭：立即渲染 (最低延迟，可能撕裂)
    ON = 1,       // 开启：使用 RenderOutputBufferAtTime 进行精确帧呈现
    AUTO = 2      // 自动：根据帧率决定 (高帧率时关闭以降低延迟)
};

/**
 * 解码统计信息
 */
struct VideoDecoderStats {
    uint64_t totalFrames;        // 接收到的帧数
    uint64_t decodedFrames;      // 解码完成的帧数（渲染的帧）
    uint64_t droppedFrames;
    uint64_t framesLost;         // 网络丢失的帧数（通过帧号跳跃检测）
    int lastFrameNumber;         // 上一帧的帧号（用于丢包检测）
    double averageDecodeTimeMs;
    double maxDecodeTimeMs;
    int64_t lastStatsCalculationTime; // 周期统计更新时间（毫秒）
    double currentFps;           // 最近 3 秒接收帧率 (Rx)
    double codecOutputFps;       // 最近 3 秒解码器输出帧率
    double renderedFps;          // 最近 3 秒成功提交帧率 (Rd)
    uint64_t codecOutputFrames;  // 解码器累计输出帧数
    // 会话平均帧率（用于串流结束后的 toast）
    int64_t sessionStartTime;           // 会话开始时间（毫秒）
    double globalAvgFps;                // 全局平均渲染帧率
    // 用于码率计算
    uint64_t totalBytesReceived;
    uint64_t lastBytesCount;
    int64_t lastBitrateCalculationTime;
    double currentBitrate;  // bps
    // 累积解码延迟（用于串流结束后的平均值计算）
    double totalDecodeTimeMs;            // 累计解码延迟（ms）
    uint64_t validDecodeFrames;          // 有效解码延迟的帧数
    // 主机处理延迟统计（来自服务器）
    uint64_t framesWithHostLatency;      // 有主机延迟数据的帧数
    double totalHostProcessingLatency;   // 累计主机处理延迟（ms）
    double avgHostProcessingLatency;     // 平均主机处理延迟（ms）
    double recentHostProcessingLatency;  // 最近 1 秒主机处理延迟（ms）
    // 分类丢帧统计（按丢弃机制分类，用于诊断性能问题）
    uint64_t droppedByL1;                // L1: sync drain-to-latest 跳过的中间帧
    uint64_t droppedByL2;                // L2: async 模式延迟过高跳帧
    uint64_t droppedByL3;                // L3: 临界延迟 IDR 恢复丢弃
    uint64_t droppedByL4;                // L4: 网络抖动突发检测丢弃
    uint64_t droppedByL5;                // L5: async 渲染跳帧（输出间隔过短+延迟偏高）
    uint64_t droppedByQueueOverflow;     // pending queue 溢出丢弃
    uint64_t droppedByTimeout;           // 输入 buffer 超时丢弃
    uint64_t syncDrainEvents;             // sync drain-to-latest 累计触发次数
    uint64_t syncDrainFrames;             // sync drain-to-latest 累计跳过帧数
    bool syncDecode;                      // 实际解码模式
    bool hostPacedPresentationActive;     // 定时提交 API 实际可用且已启用
    bool hdrVivid;                        // 码流中检测到 CUVA HDR Vivid 动态元数据
    TwoStepPresentationStats presentation;
};

/**
 * 数据分段（用于 scatter-gather 零拷贝提交）
 */
struct BufferSegment {
    const uint8_t* data;
    int length;
};

/**
 * AVCodec 视频解码器封装类
 */
class VideoDecoder {
public:
    VideoDecoder();
    ~VideoDecoder();
    
    /**
     * 初始化解码器
     * @param config 解码器配置
     * @param window 渲染窗口（来自 XComponent）
     * @return 0 成功，负数失败
     */
    int Init(const VideoDecoderConfig& config, OHNativeWindow* window);
    
    /**
     * 提交解码单元（视频帧数据）
     * @param data 帧数据
     * @param size 数据大小
     * @param frameNumber 帧号
     * @param frameType 帧类型
     * @param timestamp 时间戳（微秒）
     * @param hostProcessingLatency 主机处理延迟（1/10 ms 单位），0 表示无效
     * @return 0 成功，负数失败
     */
    int SubmitDecodeUnit(const uint8_t* data, int size, 
                          int frameNumber, VideoFrameType frameType,
                          int64_t timestamp,
                          uint16_t hostProcessingLatency = 0);
    
    /**
     * 提交解码单元（scatter-gather 零拷贝模式）
     * 直接将分散的数据段写入解码器 AVBuffer，避免中间缓冲区和额外的 memcpy
     * @param segments 数据分段数组
     * @param segmentCount 分段数量
     * @param totalSize 所有分段的总大小
     * @param frameNumber 帧号
     * @param frameType 帧类型
     * @param timestamp 时间戳（微秒）
     * @param hostProcessingLatency 主机处理延迟（1/10 ms 单位），0 表示无效
     * @return 0 成功，负数失败
     */
    int SubmitDecodeUnitScatter(const BufferSegment* segments, int segmentCount,
                                int totalSize,
                                int frameNumber, VideoFrameType frameType,
                                int64_t timestamp,
                                uint16_t hostProcessingLatency = 0);
    
    /**
     * 启动解码器
     */
    int Start();
    
    /**
     * 停止解码器
     */
    int Stop();
    
    /**
     * 清理解码器
     */
    void Cleanup();
    
    /**
     * 刷新解码器（清空缓冲区）
     */
    int Flush();
    
    /**
     * 获取解码统计信息
     */
    VideoDecoderStats GetStats() const;
    
    /**
     * 检查是否已初始化
     */
    bool IsInitialized() const { return decoder_ != nullptr; }
    
    /**
     * 检查是否正在运行
     */
    bool IsRunning() const { return running_; }
    
    /**
     * 检查解码器是否仍然有效
     * 使用 OH_VideoDecoder_IsValid 检测解码器健康状态
     * @return true 解码器有效，false 解码器已失效
     */
    bool CheckDecoderValid();
private:
    enum class DropReason {
        L1,
        L2,
        L3,
        L4,
        L5,
        QUEUE_OVERFLOW,
        TIMEOUT,
        PRESENTATION,
    };

    // AVCodec 回调
    static void OnError(OH_AVCodec* codec, int32_t errorCode, void* userData);
    static void OnOutputFormatChanged(OH_AVCodec* codec, OH_AVFormat* format, void* userData);
    static void OnInputBufferAvailable(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* data, void* userData);
    static void OnOutputBufferAvailable(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* data, void* userData);

    void ApplyHdrStaticMetadata();
    HdrMetadataWriteState staticMetadataWrite_;
    void ApplyOutputHdrMetadata(OH_AVFormat* format);
    void SetNativeWindowHdrMetadataType(OH_NativeBuffer_MetadataType metadataType,
                                        const char* source);
    
    // 获取 MIME 类型
    const char* GetMimeType(VideoCodecType codec) const;
    
    // 同步模式解码循环
    void SyncDecodeLoop();
    
    // 同步模式输入处理
    // 返回值: 1=成功, 0=正常等待/无数据, -1=API错误, kSyncNeedIdr=关键帧提交失败
    static constexpr int kSyncNeedIdr = -2;
    int SyncProcessInput(int64_t timeoutUs);
    
    // 同步模式输出处理
    // 返回值: 1=成功, 0=正常等待/无数据, -1=API错误
    int SyncProcessOutput(int64_t timeoutUs, bool& drainEmpty);
    int64_t NewestPendingInputTimeMsLocked() const;
    bool NoTrackedInputsLocked() const;
    bool AllowSyncInputLocked(VideoFrameType type);
    uint64_t DiscardDependentsLocked();
    bool RecoverFailedKeyframe();
    
    // 更新接收帧统计
    void UpdateReceivedStats(int size, int frameNumber, uint16_t hostProcessingLatency);
    
    // 更新解码帧统计
    void UpdateDecodedStats(int64_t enqueueTimeMs, uint32_t flags,
                            int64_t currentTimeMs, bool presented);

    void SubmitDecodedFrame(OH_AVCodec* codec, uint32_t index,
                            const OH_AVCodecBufferAttr& attr,
                            int64_t enqueueTimeMs, int64_t outputTimeMs);

    void RecordDroppedFrames(DropReason reason, uint64_t count = 1);
    
    // 延迟恢复：检查是否应丢弃输入帧并请求 IDR
    // 返回 -1 表示应丢弃（需要 IDR），0 表示正常处理
    int CheckLatencyRecovery(VideoFrameType frameType, int size, int frameNumber,
                             uint16_t hostProcessingLatency);
    
    // 记录帧入队时间戳（用于计算解码延迟）
    void RecordEnqueueTimestamp(int64_t timestamp, uint64_t generation);
    int64_t TakeEnqueueTimestamp(int64_t timestamp, uint64_t* generation = nullptr);
    
    // 解码器实例
    OH_AVCodec* decoder_ = nullptr;
    
    // 解码器操作互斥锁（参考官方文档：shared_lock 用于解码线程，unique_lock 用于 Flush/Stop）
    // DecoderInput/DecoderOutput 使用 shared_lock 允许并发
    // Flush/Stop 使用 unique_lock 独占，确保解码线程不会在清理期间操作解码器
    mutable std::shared_mutex codecMutex_;
    
    // 渲染窗口
    OHNativeWindow* window_ = nullptr;
    std::mutex windowMetadataMutex_;
    bool hasAppliedHdrMetadataType_ = false;
    OH_NativeBuffer_MetadataType appliedHdrMetadataType_ = OH_VIDEO_HDR_HDR10;

    // NativeRender's singleton lifetime covers the decoder session. Cache it so
    // output callbacks do not contend on the singleton mutex for every frame.
    NativeRender* render_ = nullptr;
    
    // 配置
    VideoDecoderConfig config_;
    
    // 输入缓冲区队列（异步模式使用）
    std::mutex inputMutex_;
    std::condition_variable inputCond_;
    std::queue<uint32_t> inputIndexQueue_;
    std::queue<OH_AVBuffer*> inputBufferQueue_;
    
    // 同步模式使用的待解码帧队列
    struct PendingFrame {
        std::vector<uint8_t> data;
        int frameNumber;
        VideoFrameType frameType;
        int64_t timestamp;
        uint16_t hostProcessingLatency;
        uint64_t drainGeneration;
        PresentationTargetHandle presentationTarget;
    };
    std::mutex pendingFrameMutex_;
    // 串行化直交路径与同步队列消费线程对 OH_VideoDecoder_PushInputBuffer 的提交顺序，
    // 防止队列未清空时新帧绕过待处理队列造成乱序
    std::mutex syncInputOrderMutex_;
    // Both the direct timestamp and the queued count are published under
    // timestampMutex_ before notifying. Never acquire the queue lock from it.
    std::condition_variable pendingFrameCond_;
    std::queue<PendingFrame> pendingFrameQueue_;
    // 异步模式不使用该队列；同步模式在自动档（bufferCount == 0）下保留最少 4 帧突发吸收槽，
    // 以降低热点/VPN 粘包引发的溢出 IDR；手动设置（bufferCount > 0）保留用户配置，
    // 且均不改变 VPU 硬件 effectiveBufferCount 请求
    size_t maxPendingFrames_{2};
    std::atomic<size_t> pendingFrameCount_{0};
    
    // 同步模式解码线程
    std::thread syncDecodeThread_;
    SyncOutputWait::BacklogWatch backlogWatch_;
    SyncOutputWait::DrainControl drain_;
    std::atomic<bool> syncDecodeRunning_{false};
    
    // Fixed-size timestamp ring avoids a node allocation/free for every frame.
    struct TimestampEntry {
        int64_t pts = 0;
        int64_t enqueueTimeMs = 0;
        uint64_t drainGeneration = 0;
        bool valid = false;
    };
    static constexpr size_t kTimestampEntryCount = 32;
    std::mutex timestampMutex_;
    std::array<TimestampEntry, kTimestampEntryCount> timestampEntries_{};
    size_t timestampWriteCount_ = 0;
    
    // 统计信息
    mutable std::mutex statsMutex_;
    VideoDecoderStats stats_{};
    uint64_t recentHostLatencyWindowFrames_{0};
    double recentHostLatencyWindowTotalMs_{0.0};
    int64_t recentHostLatencyWindowStartTimeMs_{0};
    RollingFrameRateTracker receivedFrameRate_;
    mutable std::mutex outputRateMutex_;
    RollingFrameRateTracker codecOutputFrameRate_;
    RollingFrameRateTracker renderedFrameRate_;

    // Output/drop counters are updated atomically so decoder callbacks never
    // wait on the receive-statistics snapshot mutex.
    std::atomic<uint64_t> codecOutputFrames_{0};
    std::atomic<uint64_t> decodedFrames_{0};
    std::atomic<uint64_t> droppedFrames_{0};
    std::atomic<uint64_t> droppedByL1_{0};
    std::atomic<uint64_t> droppedByL2_{0};
    std::atomic<uint64_t> droppedByL3_{0};
    std::atomic<uint64_t> droppedByL4_{0};
    std::atomic<uint64_t> droppedByL5_{0};
    std::atomic<uint64_t> droppedByQueueOverflow_{0};
    std::atomic<uint64_t> droppedByTimeout_{0};
    mutable std::mutex decodeStatsMutex_;
    uint64_t decodeTotalTimeMs_{0};
    uint64_t decodeValidFrames_{0};
    double decodeAverageTimeMs_{0.0};
    int64_t decodeMaxTimeMs_{0};

    // Sync diagnostics are owned by syncDecodeThread_.
    uint64_t syncDrainEventsSinceLog_{0};
    uint64_t syncDrainFramesSinceLog_{0};
    std::atomic<uint64_t> syncDrainEvents_{0};
    std::atomic<uint64_t> syncDrainFrames_{0};

    // 会话开始阶段扫描 CUVA T.35 元数据，仅用于状态观测。
    std::atomic<uint32_t> hdrVividProbeDecodeUnits_{0};
    std::atomic<bool> hdrVividProbeActive_{false};
    std::atomic<bool> hdrVividDetected_{false};
    
    // 运行状态
    std::atomic<bool> running_{false};
    std::atomic<bool> configured_{false};
    
    // 首帧标志
    std::atomic<bool> firstFrameReceived_{false};
    
    // 延迟恢复状态
    std::atomic<int64_t> lastInstantDecodeTimeMs_{0};  // 最近一帧的实际解码耗时 (ms)
    std::atomic<bool> latencyRecoveryActive_{false};    // 是否已请求 IDR 恢复
    std::atomic<int64_t> latencyRecoveryStartMs_{0};    // 进入 drop-until-IDR 的起始时间 (ms)，用于超时兜底
    
    // === 精确解码时间统计（排除队列等待） ===
    std::atomic<int64_t> lastOutputTimeMs_{0};          // 上一帧解码输出时间 (ms)
    
    // === 网络抖动检测（突发帧到达 → 主动 Flush + IDR） ===
    std::atomic<int64_t> lastFrameArrivalMs_{0};        // 上一帧到达时间 (ms)
    std::atomic<int> burstFrameCount_{0};               // 连续突发帧计数
    
    // === 异步模式渲染跳帧（Render Skip） ===
    std::atomic<int64_t> lastAsyncRenderTimeMs_{0};     // 上一次异步渲染时间 (ms)
    std::atomic<int64_t> lastAsyncOutputTimeMs_{0};     // 上一次回调到达时间 (ms)，用于 L5 输出间隔检测
    std::atomic<int64_t> lastPipelineWarningTimeMs_{0};
    std::atomic<int> consecutiveCriticalPipelineFrames_{0};
    
    // 解码器健康检查状态
    std::atomic<int64_t> lastHealthCheckTimeMs_{0};     // 上次健康检查时间 (ms)
    std::atomic<int> consecutiveErrors_{0};             // 连续错误计数
};

/**
 * 解码器能力信息（通过 OH_AVCapability API 从硬件查询）
 */
struct DecoderCapabilities {
    bool supportsH264;
    bool supportsHEVC;
    bool supportsAV1;
    int maxWidth;
    int maxHeight;
    int maxFps;
    // 扩展能力信息
    bool supportsLowLatency;     // 硬件是否真正支持低延迟特性
    bool supports4K60;           // 是否支持 4K@60fps
    bool supports4K120;          // 是否支持 4K@120fps
    bool supports1080p120;       // 是否支持 1080p@120fps
    int maxInstances;            // 最大解码器实例数
};

/**
 * 全局视频解码器实例（简化接口）
 */
namespace VideoDecoderInstance {
    /**
     * 检测解码器能力
     */
    DecoderCapabilities GetCapabilities();
    
    /**
     * 检测是否支持指定的编解码器
     */
    bool IsCodecSupported(VideoCodecType codec);
    
    /**
     * 初始化解码器（从 moonlight-common-c 回调调用，不带 window）
     * @param fps 帧率（支持小数，如 59.94）
     */
    int Init(int videoFormat, int width, int height, double fps, void* window);
    
    /**
     * 初始化解码器（从 NAPI 调用，带 OHNativeWindow）
     */
    bool Init(OHNativeWindow* window);
    
    /**
     * 设置视频参数（从 moonlight-common-c 回调调用）
     * @param fps 帧率（支持小数，如 59.94）
     */
    int Setup(int videoFormat, int width, int height, double fps);
    
    /**
     * 设置 HDR 配置
     * @param enableHdr 是否启用 HDR
     * @param hdrType HDR 类型 (0=SDR, 1=HDR10, 2=HLG)
     * @param colorSpace 颜色空间 (0=REC_601, 1=REC_709, 2=REC_2020)
     * @param colorRange 颜色范围 (0=Limited, 1=Full)
     */
    void SetHdrConfig(bool enableHdr, int hdrType, int colorSpace, int colorRange);

    /**
     * 设置服务端传递的 HDR10 静态元数据。
     * @param metadata SMPTE 2086 + CTA-861.3 元数据，nullptr 表示清空。
     */
    void SetHdrStaticMetadata(const Smpte2086Metadata* metadata);
    
    /**
     * 重置 HDR 配置到默认值 (SDR)
     * 在串流会话完全结束时调用，而不是在解码器重建时调用
     */
    void ResetHdrConfig();
    
    /**
     * 设置解码器缓冲区数量
        * @param count 解码队列深度 (0=自动，2-8=指定数量)
     */
    void SetBufferCount(int count);
    
    /**
     * 设置解码器工作模式
        * @param syncMode 是否使用同步模式 (true=同步模式，极低延迟; false=异步模式，默认)
        * 同步模式需要 API 20+：使用主动轮询代替回调，并在输出侧只渲染最新帧，
        * 以最低输入延迟为优先，代价是拥塞时平滑性可能略差。
     */
    void SetSyncMode(bool syncMode);
    
    /**
     * 设置 VRR (Variable Refresh Rate) 可变刷新率模式
     * @param enabled 是否启用 VRR
     * 
     * 启用后解码器输出将适配可变刷新率显示，根据视频内容动态调整屏幕刷新率。
     * 
     * 注意：
     * 1. 只支持硬件解码后直接送显的场景
     * 2. 当刷新率小于视频帧率时，会丢弃部分视频帧以节省功耗
     * 3. 游戏串流场景下可能不适合（丢帧会影响体验）
     * 4. 需要 API 15+ (HarmonyOS) 支持
     */
    void SetVrrEnabled(bool enabled);
    
    /**
     * 设置精确帧率（支持小数，如 59.94）
     * 用于帧率限制功能精确计算帧间隔
     * @param fps 精确帧率
     */
    void SetPreciseFps(double fps);
    
    /**
     * 启用/禁用后处理滤镜（暗区抖动补偿）
     * 需要在串流开始前调用
     */
    void SetPostProcessEnabled(bool enabled);

    /**
     * SDR→HDR 配置
     */
    void SetSdrToHdr(bool enabled, float peakNits, float saturation, float contrast);

    // 跨实例保留的后处理配置（全局变量）
    extern int g_upscaleMode;
    extern float g_upscaleSharpness;
    extern bool g_ditherEnabled;

    void SetUpscaleConfig(int mode, float sharpness);

    /**
     * 获取当前解码器模式
     */
    bool IsSyncMode();
    
    /**
     * 提交解码单元
     * @param hostProcessingLatency 主机处理延迟（1/10 ms 单位）
     * @param presentationTimeUs common-c 生成的 host PTS（微秒），-1 时回退帧号推导
     */
    int SubmitDecodeUnit(const uint8_t* data, int size, int frameNumber, int frameType,
                         uint16_t hostProcessingLatency = 0, int64_t presentationTimeUs = -1);
    
    /**
     * 提交解码单元（scatter-gather 零拷贝模式）
     * 直接将分散的数据段写入解码器 AVBuffer，避免中间缓冲区和额外的 memcpy
     * @param segments 数据分段数组
     * @param segmentCount 分段数量
     * @param totalSize 所有分段的总大小
     * @param frameNumber 帧号
     * @param frameType 帧类型
     * @param hostProcessingLatency 主机处理延迟（1/10 ms 单位）
     * @param presentationTimeUs common-c 生成的 host PTS（微秒），-1 时回退帧号推导
     * @return 0 成功，负数失败
     */
    int SubmitDecodeUnitScatter(const BufferSegment* segments, int segmentCount,
                                int totalSize, int frameNumber, int frameType,
                                uint16_t hostProcessingLatency = 0,
                                int64_t presentationTimeUs = -1);
    
    /**
     * 启动解码器
     */
    int Start();
    
    /**
     * 停止解码器
     */
    int Stop();
    
    /**
     * 清理解码器
     */
    void Cleanup();
    
    /**
     * 获取统计信息
     */
    VideoDecoderStats GetStats();
    
    /**
     * 从后台恢复解码器
     * 当应用从后台切回前台时调用
     */
    void Resume();
}

#endif // VIDEO_DECODER_H
