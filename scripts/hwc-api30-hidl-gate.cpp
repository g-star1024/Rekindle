#include <algorithm>
#include <array>
#include <cinttypes>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <dlfcn.h>
#include <mutex>
#include <optional>
#include <vector>
#include <unistd.h>

#include <android/hardware/graphics/composer/2.4/IComposer.h>
#include <android/hardware/graphics/composer/2.4/IComposerClient.h>
#include <binder/ProcessState.h>
#include <hardware/hardware.h>
#include <hardware/hwcomposer2.h>
#include <composer-command-buffer/2.4/ComposerCommandBuffer.h>
#include <composer-vts/2.4/GraphicsComposerCallback.h>
#include <utils/StrongPointer.h>

namespace {

namespace V2_1 = android::hardware::graphics::composer::V2_1;
namespace V2_4 = android::hardware::graphics::composer::V2_4;
using android::sp;
using android::hardware::Return;
using android::hardware::Void;
using android::hardware::hidl_vec;
using android::hardware::graphics::composer::V2_1::Config;
using android::hardware::graphics::composer::V2_1::Display;
using Vsync = android::hardware::graphics::composer::V2_1::IComposerClient::Vsync;
using android::hardware::graphics::composer::V2_4::Error;
using android::hardware::graphics::composer::V2_4::IComposer;
using android::hardware::graphics::composer::V2_4::IComposerClient;
using android::hardware::graphics::composer::V2_4::VsyncPeriodChangeTimeline;
using android::hardware::graphics::composer::V2_4::VsyncPeriodNanos;
using android::hardware::graphics::composer::V2_4::vts::GraphicsComposerCallback;

int64_t monotonicNow() {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000000000 + ts.tv_nsec;
}

class TimingCallback final : public GraphicsComposerCallback {
  public:
    Return<void> onHotplug(Display display,
                           V2_1::IComposerCallback::Connection connected) override {
        std::lock_guard<std::mutex> lock(mVsyncMutex);
        std::printf("HOTPLUG display=%" PRIu64 " connected=%d\n", display,
                    static_cast<int>(connected));
        if (connected == V2_1::IComposerCallback::Connection::CONNECTED) {
            mDisplay = display;
            mHaveDisplay = true;
        } else if (mDisplay == display) {
            mHaveDisplay = false;
        }
        return Void();
    }

    std::optional<Display> hotpluggedDisplay() {
        std::lock_guard<std::mutex> lock(mVsyncMutex);
        if (!mHaveDisplay) {
            return std::nullopt;
        }
        return mDisplay;
    }

    Return<void> onVsync_2_4(Display display, int64_t timestamp,
                             VsyncPeriodNanos vsyncPeriodNanos) override {
        std::lock_guard<std::mutex> lock(mVsyncMutex);
        const size_t slot = mVsyncCount % mVsyncs.size();
        mVsyncs[slot] = timestamp;
        mVsyncPeriods[slot] = vsyncPeriodNanos;
        ++mVsyncCount;
        std::printf("VSYNC display=%" PRIu64 " timestamp=%" PRId64
                    " period=%u sequence=%" PRIu64 "\n",
                    display, timestamp, vsyncPeriodNanos, mVsyncCount);
        return Void();
    }

    bool hasVsync(int64_t timestamp) {
        std::lock_guard<std::mutex> lock(mVsyncMutex);
        const uint64_t retained = std::min<uint64_t>(mVsyncCount, mVsyncs.size());
        for (uint64_t i = 0; i < retained; ++i) {
            if (mVsyncs[i] == timestamp) {
                return true;
            }
        }
        return false;
    }

    VsyncPeriodNanos periodForVsync(int64_t timestamp) {
        std::lock_guard<std::mutex> lock(mVsyncMutex);
        const uint64_t retained = std::min<uint64_t>(mVsyncCount, mVsyncs.size());
        for (uint64_t i = 0; i < retained; ++i) {
            if (mVsyncs[i] == timestamp) {
                return mVsyncPeriods[i];
            }
        }
        return 0;
    }

    uint64_t vsyncCount() {
        std::lock_guard<std::mutex> lock(mVsyncMutex);
        return mVsyncCount;
    }

  private:
    std::mutex mVsyncMutex;
    std::array<int64_t, 128> mVsyncs{};
    std::array<VsyncPeriodNanos, 128> mVsyncPeriods{};
    uint64_t mVsyncCount{0};
    Display mDisplay{0};
    bool mHaveDisplay{false};
};

template <typename E>
bool expectError(const char* name, E actual, E expected) {
    const bool passed = actual == expected;
    std::printf("CASE %s expected=%d actual=%d result=%s\n", name,
                static_cast<int>(expected), static_cast<int>(actual),
                passed ? "PASS" : "FAIL");
    return passed;
}

bool expectTrue(const char* name, bool condition, int64_t actual = 0) {
    std::printf("CHECK %s actual=%" PRId64 " result=%s\n", name, actual,
                condition ? "PASS" : "FAIL");
    return condition;
}

struct Hwc2HotplugState {
    hwc2_display_t display{UINT64_MAX};
};

void onHwc2Hotplug(hwc2_callback_data_t data, hwc2_display_t display,
                   int32_t connection) {
    if (connection == HWC2_CONNECTION_CONNECTED) {
        static_cast<Hwc2HotplugState*>(data)->display = display;
    }
    std::printf("HWC2_HOTPLUG display=%" PRIu64 " connection=%d\n", display,
                connection);
}

int runHwc2NullParameterGate() {
    int failures = 0;
    void* library = dlopen("/vendor/lib64/hw/hwcomposer.drm_minigbm.so",
                           RTLD_NOW | RTLD_LOCAL);
    if (!library) {
        std::printf("HWC2_DLOPEN error=%s\n", dlerror());
    }
    const hw_module_t* module = library
            ? reinterpret_cast<const hw_module_t*>(dlsym(library, HAL_MODULE_INFO_SYM_AS_STR))
            : nullptr;
    if (library && !module) {
        std::printf("HWC2_DLSYM error=%s\n", dlerror());
    }
    failures += !expectTrue("hwc2-module-load", module != nullptr,
                            module != nullptr ? 0 : -1);
    if (!module) {
        if (library) {
            dlclose(library);
        }
        std::printf("HWC2_NULL_PARAMETER_GATE failures=%d result=FAIL\n", failures);
        return failures;
    }

    hwc2_device_t* device = nullptr;
    const int openResult = hwc2_open(module, &device);
    failures += !expectTrue("hwc2-open", openResult == 0, openResult);
    if (openResult != 0) {
        dlclose(library);
        std::printf("HWC2_NULL_PARAMETER_GATE failures=%d result=FAIL\n", failures);
        return failures;
    }

    auto registerCallback = reinterpret_cast<HWC2_PFN_REGISTER_CALLBACK>(
            device->getFunction(device, HWC2_FUNCTION_REGISTER_CALLBACK));
    auto setActiveConfig = reinterpret_cast<HWC2_PFN_SET_ACTIVE_CONFIG_WITH_CONSTRAINTS>(
            device->getFunction(device, HWC2_FUNCTION_SET_ACTIVE_CONFIG_WITH_CONSTRAINTS));
    failures += !expectTrue("hwc2-entry-points",
                            registerCallback != nullptr && setActiveConfig != nullptr);
    if (!registerCallback || !setActiveConfig) {
        hwc2_close(device);
        dlclose(library);
        std::printf("HWC2_NULL_PARAMETER_GATE failures=%d result=FAIL\n", failures);
        return failures;
    }

    Hwc2HotplugState state;
    const int callbackResult = registerCallback(
            device, HWC2_CALLBACK_HOTPLUG, &state,
            reinterpret_cast<hwc2_function_pointer_t>(onHwc2Hotplug));
    failures += !expectTrue("hwc2-register-hotplug",
                            callbackResult == HWC2_ERROR_NONE, callbackResult);
    failures += !expectTrue("hwc2-primary-display", state.display != UINT64_MAX,
                            static_cast<int64_t>(state.display));
    if (state.display != UINT64_MAX) {
        hwc_vsync_period_change_timeline timeline{};
        const int32_t nullConstraints = setActiveConfig(
                device, state.display, 1, nullptr, &timeline);
        failures += !expectTrue("hwc2-null-constraints-bad-parameter",
                                nullConstraints == HWC2_ERROR_BAD_PARAMETER,
                                nullConstraints);

        hwc_vsync_period_change_constraints constraints{};
        const int32_t nullTimeline = setActiveConfig(
                device, state.display, 1, &constraints, nullptr);
        failures += !expectTrue("hwc2-null-timeline-bad-parameter",
                                nullTimeline == HWC2_ERROR_BAD_PARAMETER,
                                nullTimeline);
    }

    hwc2_close(device);
    dlclose(library);
    std::printf("HWC2_NULL_PARAMETER_GATE failures=%d result=%s\n", failures,
                failures ? "FAIL" : "PASS");
    return failures;
}

class PresentCommandReader final : public V2_4::CommandReaderBase {
  public:
    void reset() {
        V2_4::CommandReaderBase::reset();
        mErrors.clear();
        mCommandCount = 0;
        mPresentFenceReceived = false;
        mUnexpectedCommand = -1;
    }

    bool parse() {
        while (!isEmpty()) {
            V2_1::IComposerClient::Command command;
            uint16_t length = 0;
            if (!beginCommand(&command, &length)) {
                return false;
            }
            ++mCommandCount;
            switch (command) {
                case V2_1::IComposerClient::Command::SELECT_DISPLAY:
                    if (length != 2) {
                        return false;
                    }
                    read64();
                    break;
                case V2_1::IComposerClient::Command::SET_ERROR: {
                    const uint32_t location = read();
                    const int32_t error = readSigned();
                    mErrors.push_back({location, error});
                    break;
                }
                case V2_1::IComposerClient::Command::SET_PRESENT_FENCE: {
                    const int fence = readFence();
                    if (fence >= 0) {
                        close(fence);
                    }
                    mPresentFenceReceived = true;
                    break;
                }
                case V2_1::IComposerClient::Command::SET_RELEASE_FENCES:
                    for (uint16_t i = 0; i < length / 3; ++i) {
                        read64();
                        const int fence = readFence();
                        if (fence >= 0) {
                            close(fence);
                        }
                    }
                    break;
                case V2_1::IComposerClient::Command::SET_CHANGED_COMPOSITION_TYPES:
                case V2_1::IComposerClient::Command::SET_DISPLAY_REQUESTS:
                    for (uint16_t i = 0; i < length; ++i) {
                        read();
                    }
                    break;
                default:
                    if (mUnexpectedCommand < 0) {
                        mUnexpectedCommand = static_cast<int>(command);
                    }
                    for (uint16_t i = 0; i < length; ++i) {
                        read();
                    }
                    break;
            }
            endCommand();
        }
        return mUnexpectedCommand < 0 && mErrors.empty();
    }

    const std::vector<std::pair<uint32_t, int32_t>>& errors() const {
        return mErrors;
    }

    size_t commandCount() const {
        return mCommandCount;
    }

    bool presentFenceReceived() const {
        return mPresentFenceReceived;
    }

    int unexpectedCommand() const {
        return mUnexpectedCommand;
    }

  private:
    std::vector<std::pair<uint32_t, int32_t>> mErrors;
    size_t mCommandCount{0};
    bool mPresentFenceReceived{false};
    int mUnexpectedCommand{-1};
};

bool drivePresent(const sp<IComposerClient>& client, Display display, const char* label,
                  V2_4::CommandWriterBase& writer, PresentCommandReader& reader) {
    writer.reset();
    reader.reset();
    writer.selectDisplay(display);
    writer.presentDisplay();

    bool inputQueueChanged = false;
    uint32_t inputLength = 0;
    hidl_vec<android::hardware::hidl_handle> inputHandles;
    if (!writer.writeQueue(&inputQueueChanged, &inputLength, &inputHandles)) {
        std::printf("PRESENT %s write-queue result=FAIL\n", label);
        return false;
    }
    if (inputQueueChanged) {
        auto queueReturn = client->setInputCommandQueue(*writer.getMQDescriptor());
        V2_1::Error queueError = queueReturn;
        if (!queueReturn.isOk() || queueError != V2_1::Error::NONE) {
            std::printf("PRESENT %s input-queue error=%d result=FAIL\n", label,
                        static_cast<int>(queueError));
            return false;
        }
    }

    V2_1::Error executeError = V2_1::Error::BAD_PARAMETER;
    bool outputQueueChanged = false;
    uint32_t outputLength = 0;
    hidl_vec<android::hardware::hidl_handle> outputHandles;
    auto executeReturn = client->executeCommands_2_3(
            inputLength, inputHandles,
            [&](V2_1::Error returned, bool changed, uint32_t length,
                const hidl_vec<android::hardware::hidl_handle>& handles) {
                executeError = returned;
                outputQueueChanged = changed;
                outputLength = length;
                outputHandles = handles;
            });
    if (!executeReturn.isOk() || executeError != V2_1::Error::NONE) {
        std::printf("PRESENT %s execute error=%d result=FAIL\n", label,
                    static_cast<int>(executeError));
        return false;
    }

    if (outputQueueChanged) {
        V2_1::Error outputError = V2_1::Error::BAD_PARAMETER;
        bool descriptorSet = false;
        auto outputReturn = client->getOutputCommandQueue(
                [&](V2_1::Error returned,
                    const android::hardware::MQDescriptorSync<uint32_t>& descriptor) {
                    outputError = returned;
                    descriptorSet = reader.setMQDescriptor(descriptor);
                });
        if (!outputReturn.isOk() || outputError != V2_1::Error::NONE || !descriptorSet) {
            std::printf("PRESENT %s output-queue error=%d descriptor=%d result=FAIL\n",
                        label, static_cast<int>(outputError), descriptorSet);
            return false;
        }
    }
    if (!reader.readQueue(outputLength, outputHandles)) {
        std::printf("PRESENT %s read-queue length=%u result=FAIL\n", label,
                    outputLength);
        return false;
    }
    const bool parsed = reader.parse();
    for (const auto& error : reader.errors()) {
        std::printf("PRESENT %s command-location=%u error=%d\n", label, error.first,
                    error.second);
    }
    std::printf("PRESENT %s commands=%zu present-fence=%d unexpected=%d errors=%zu result=%s\n",
                label, reader.commandCount(), reader.presentFenceReceived(),
                reader.unexpectedCommand(), reader.errors().size(),
                parsed ? "PASS" : "FAIL");
    return parsed;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc == 2 && std::strcmp(argv[1], "--hwc2-null-parameters") == 0) {
        return runHwc2NullParameterGate();
    }

    std::printf("HWC_API30_HIDL_GATE boot-time=%" PRId64 "\n", monotonicNow());
    int failures = 0;

    android::ProcessState::self()->startThreadPool();
    sp<IComposer> composer = IComposer::getService();
    if (composer == nullptr) {
        std::printf("FATAL IComposer::getService returned null\n");
        return 2;
    }

    Error createError = Error::BAD_PARAMETER;
    sp<IComposerClient> client;
    auto createReturn = composer->createClient_2_4(
            [&](Error error, const sp<IComposerClient>& created) {
                createError = error;
                client = created;
            });
    if (!createReturn.isOk() || createError != Error::NONE || client == nullptr) {
        std::printf("FATAL createClient_2_4 transport=%s error=%d client=%p\n",
                    createReturn.description().c_str(), static_cast<int>(createError),
                    client.get());
        return 2;
    }

    sp<TimingCallback> callback = new TimingCallback();
    auto registerReturn = client->registerCallback_2_4(callback);
    if (!registerReturn.isOk()) {
        std::printf("FATAL registerCallback_2_4: %s\n",
                    registerReturn.description().c_str());
        return 2;
    }

    std::optional<Display> hotplugged;
    for (int i = 0; i < 100 && !hotplugged.has_value(); ++i) {
        hotplugged = callback->hotpluggedDisplay();
        if (!hotplugged.has_value()) {
            usleep(20000);
        }
    }
    if (!hotplugged.has_value()) {
        std::printf("FATAL no hotplugged display\n");
        return 2;
    }
    const Display display = hotplugged.value();
    std::printf("DISPLAY handle=%" PRIu64 "\n", display);

    hidl_vec<Config> configs;
    V2_1::Error configError = V2_1::Error::BAD_PARAMETER;
    auto configReturn = client->getDisplayConfigs(display,
            [&](V2_1::Error error, hidl_vec<Config> values) {
                configError = error;
                configs = std::move(values);
            });
    if (!configReturn.isOk() || configError != V2_1::Error::NONE || configs.size() < 2) {
        std::printf("FATAL getDisplayConfigs transport=%s error=%d count=%zu\n",
                    configReturn.description().c_str(), static_cast<int>(configError),
                    configs.size());
        return 2;
    }

    Config original = 0;
    V2_1::Error activeError = V2_1::Error::BAD_PARAMETER;
    auto activeReturn = client->getActiveConfig(display,
            [&](V2_1::Error error, Config config) {
                activeError = error;
                original = config;
            });
    if (!activeReturn.isOk() || activeError != V2_1::Error::NONE) {
        std::printf("FATAL getActiveConfig transport=%s error=%d\n",
                    activeReturn.description().c_str(), static_cast<int>(activeError));
        return 2;
    }
    std::printf("CONFIG count=%zu original=%u\n", configs.size(), original);

    Config target = original;
    for (const Config config : configs) {
        if (config != original) {
            target = config;
            break;
        }
    }
    if (target == original) {
        std::printf("FATAL no alternate config\n");
        return 2;
    }

    VsyncPeriodNanos originalPeriod = 0;
    Error periodError = Error::BAD_PARAMETER;
    auto periodReturn = client->getDisplayVsyncPeriod(display,
            [&](Error error, VsyncPeriodNanos period) {
                periodError = error;
                originalPeriod = period;
            });
    if (!periodReturn.isOk() || periodError != Error::NONE || originalPeriod == 0) {
        std::printf("FATAL getDisplayVsyncPeriod transport=%s error=%d period=%u\n",
                    periodReturn.description().c_str(), static_cast<int>(periodError),
                    originalPeriod);
        return 2;
    }
    std::printf("PERIOD original=%u\n", originalPeriod);

    auto vsyncReturn = client->setVsyncEnabled(display, Vsync::ENABLE);
    V2_1::Error vsyncError = vsyncReturn;
    if (!vsyncReturn.isOk() || vsyncError != V2_1::Error::NONE) {
        std::printf("FATAL setVsyncEnabled transport=%s error=%d\n",
                    vsyncReturn.description().c_str(), static_cast<int>(vsyncError));
        return 2;
    }

    Config invalid = 0x3fffffff;
    while (std::find(configs.begin(), configs.end(), invalid) != configs.end()) {
        ++invalid;
    }
    IComposerClient::VsyncPeriodChangeConstraints constraints{};
    constraints.desiredTimeNanos = monotonicNow() + 1000000000;
    constraints.seamlessRequired = false;
    VsyncPeriodChangeTimeline timeline{};
    Error error = Error::BAD_PARAMETER;
    auto call = client->setActiveConfigWithConstraints(display, invalid, constraints,
            [&](Error returned, VsyncPeriodChangeTimeline returnedTimeline) {
                error = returned;
                timeline = returnedTimeline;
            });
    if (!call.isOk()) {
        std::printf("FATAL invalid-config transport: %s\n", call.description().c_str());
        return 2;
    }
    failures += !expectError("invalid-config", error, Error::BAD_CONFIG);

    constraints.desiredTimeNanos = monotonicNow() + 1000000000;
    constraints.seamlessRequired = true;
    error = Error::BAD_PARAMETER;
    call = client->setActiveConfigWithConstraints(display, original, constraints,
            [&](Error returned, VsyncPeriodChangeTimeline returnedTimeline) {
                error = returned;
                timeline = returnedTimeline;
            });
    if (!call.isOk()) {
        std::printf("FATAL seamless transport: %s\n", call.description().c_str());
        return 2;
    }
    failures += !expectError("seamless-required", error, Error::SEAMLESS_NOT_ALLOWED);

    (void)callback->takeLastVsyncPeriodChangeTimeline();
    const int64_t desired = monotonicNow() + 1500000000;
    constraints.desiredTimeNanos = desired;
    constraints.seamlessRequired = false;
    error = Error::BAD_PARAMETER;
    timeline = {};
    call = client->setActiveConfigWithConstraints(display, target, constraints,
            [&](Error returned, VsyncPeriodChangeTimeline returnedTimeline) {
                error = returned;
                timeline = returnedTimeline;
            });
    if (!call.isOk()) {
        std::printf("FATAL delayed-switch transport: %s\n", call.description().c_str());
        return 2;
    }
    failures += !expectError("delayed-switch", error, Error::NONE);
    std::printf("RETURN_TIMELINE desired=%" PRId64 " applied=%" PRId64
                " refresh=%" PRId64 " refreshRequired=%u\n",
                desired, timeline.newVsyncAppliedTimeNanos,
                timeline.refreshTimeNanos, timeline.refreshRequired);
    failures += !expectTrue("return-applied-is-desired",
                            timeline.newVsyncAppliedTimeNanos == desired,
                            timeline.newVsyncAppliedTimeNanos);
    failures += !expectTrue("return-refresh-required", timeline.refreshRequired,
                            timeline.refreshRequired);
    failures += !expectTrue("return-refresh-before-applied",
                            timeline.refreshTimeNanos < timeline.newVsyncAppliedTimeNanos,
                            timeline.refreshTimeNanos);
    V2_4::CommandWriterBase writer(1024);
    PresentCommandReader reader;
    bool presentStreamOk = true;
    int presentCount = 0;
    std::optional<VsyncPeriodChangeTimeline> updated;
    for (int i = 0; i < 250 && !updated.has_value(); ++i) {
        char label[48];
        std::snprintf(label, sizeof(label), "delayed-switch-%03d", i + 1);
        presentStreamOk = drivePresent(client, display, label, writer, reader) && presentStreamOk;
        ++presentCount;
        updated = callback->takeLastVsyncPeriodChangeTimeline();
        if (!updated.has_value()) {
            usleep(20000);
        }
    }
    failures += !expectTrue("delayed-switch-present-stream",
                            presentStreamOk && presentCount > 0, presentCount);
    if (!updated.has_value()) {
        std::printf("CHECK timing-callback result=FAIL\n");
        ++failures;
    } else {
        std::printf("CALLBACK_TIMELINE applied=%" PRId64 " refresh=%" PRId64
                    " refreshRequired=%u\n",
                    updated->newVsyncAppliedTimeNanos, updated->refreshTimeNanos,
                    updated->refreshRequired);
        failures += !expectTrue("callback-applied-not-before-desired",
                                updated->newVsyncAppliedTimeNanos >= desired,
                                updated->newVsyncAppliedTimeNanos);
        failures += !expectTrue("callback-no-refresh-required",
                                !updated->refreshRequired, updated->refreshRequired);
        failures += !expectTrue("callback-time-is-real-vsync",
                                callback->hasVsync(updated->newVsyncAppliedTimeNanos),
                                updated->newVsyncAppliedTimeNanos);
    }

    Config observed = 0;
    V2_1::Error observedError = V2_1::Error::BAD_PARAMETER;
    for (int i = 0; i < 250; ++i) {
        auto observedReturn = client->getActiveConfig(display,
                [&](V2_1::Error returned, Config config) {
                    observedError = returned;
                    observed = config;
                });
        if (observedReturn.isOk() && observedError == V2_1::Error::NONE &&
            observed == target) {
            break;
        }
        usleep(20000);
    }
    failures += !expectTrue("active-config-switched", observed == target, observed);

    VsyncPeriodNanos targetPeriod = 0;
    Error targetPeriodError = Error::BAD_PARAMETER;
    auto targetPeriodReturn = client->getDisplayVsyncPeriod(display,
            [&](Error returned, VsyncPeriodNanos period) {
                targetPeriodError = returned;
                targetPeriod = period;
            });
    failures += !expectTrue("target-period-query",
                            targetPeriodReturn.isOk() && targetPeriodError == Error::NONE &&
                            targetPeriod > 0,
                            targetPeriod);
    if (updated.has_value() && targetPeriod > 0) {
        const VsyncPeriodNanos callbackPeriod =
                callback->periodForVsync(updated->newVsyncAppliedTimeNanos);
        failures += !expectTrue("target-period-matches-callback",
                                callbackPeriod == targetPeriod, callbackPeriod);
    }

    auto restoreReturn = client->setActiveConfig(display, original);
    V2_1::Error restoreError = restoreReturn;
    failures += !expectTrue("restore-call",
                            restoreReturn.isOk() && restoreError == V2_1::Error::NONE,
                            static_cast<int>(restoreError));
    failures += !drivePresent(client, display, "restore", writer, reader);
    for (int i = 0; i < 250; ++i) {
        client->getActiveConfig(display, [&](V2_1::Error returned, Config config) {
            observedError = returned;
            observed = config;
        });
        if (observedError == V2_1::Error::NONE && observed == original) {
            break;
        }
        usleep(20000);
    }
    failures += !expectTrue("active-config-restored", observed == original, observed);
    std::printf("VSYNC_COUNT=%" PRIu64 " invalid-vsync=%d invalid-vsync-2-4=%d\n",
                callback->vsyncCount(), callback->getInvalidVsyncCount(),
                callback->getInvalidVsync_2_4Count());
    std::printf("HWC_API30_HIDL_GATE failures=%d result=%s\n", failures,
                failures == 0 ? "PASS" : "FAIL");
    return failures == 0 ? 0 : 1;
}
