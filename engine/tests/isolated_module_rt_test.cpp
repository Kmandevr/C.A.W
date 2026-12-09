// An isolated component's block in the Engine's callback allocates nothing: hits, misses, parameters, a reset and a
// crash.
#include <chrono>
#include <string>
#include <thread>
#include <vector>

#include "alloc_counter.h"
#include "engine.h"
#include "isolation/isolated_module.h"
#include "native_component_test_path.h"
#include "test.h"
#include "test_signal.h"

using namespace caw;
using caw::isolation::IsolatedModuleProcessor;

TEST(engine_process_never_allocates_with_an_isolated_component) {
    const char* path = caw::test::nativeComponentPath();
    CHECK(path != nullptr);
    if (!path) return;
    const char* gain = "org.caw.tests.native-loader.gain";
    IsolatedModuleProcessor::allowTestFaultsForTest(true);
    Engine e(48000);
    const ModuleLoadResult loaded = e.loadNativeComponent(path, gain, NativeModuleTrust::Isolated);
    CHECK(loaded.success);
    if (!loaded.success) return;
    ProjectSpec p = cawtest::testSignalProject(
        {cawtest::testSignalLayer("t", cawtest::Shape::Sine, {{"freq", 330.0}, {"level", 0.5}}, {{gain, {{"left", 2.0}}}})},
        120, 1);
    p.masterComponents = {{gain, {{"right", 0.5}}}};
    ProjectAutomationLaneSpec lane;  // per-sample values: they reach the host every 8 frames
    lane.targetType = "component";
    lane.moduleId = "t";
    lane.component = 0;
    lane.target = "right";
    lane.points = {{0, 0.0}, {8, 2.0}, {16, 0.5}};
    p.automation.push_back(lane);
    CHECK(e.setProject(p).find("\"ok\":true") != std::string::npos);
    IsolatedModuleProcessor::allowTestFaultsForTest(false);
    e.play();
    std::vector<float> l(64), r(64);
    for (int k = 0; k < 20; ++k) {
        e.process(l.data(), r.data(), 64);
        CHECK(IsolatedModuleProcessor::waitForHostsForTest(5000));
    }
    std::size_t operations = 0;
    for (int round = 0; round < 12; ++round) {
        e.setComponentParam("t", 0, "left", 0.5 + 0.1 * round);  // control thread, outside the count
        e.setComponentParam("", 0, "right", 0.1 * round);
        if (round == 6) {  // a crash: the blocks miss (dry) while the supervisor restarts the host
            const auto live = IsolatedModuleProcessor::liveForTest();
            std::string error;
            CHECK(!live.empty() && live.front()->host() &&
                  live.front()->host()->sendTestFault(caw::isolation::ControlFault::Crash, 0, &error));
        }
        for (int k = 0; k < 20; ++k) {
            const auto live = round == 3 && k == 0 ? IsolatedModuleProcessor::liveForTest()
                                                   : std::vector<IsolatedModuleProcessor*>{};
            {
                cawtest::AllocationScope scope;
                if (!live.empty()) live.front()->reset();  // back from a bypass: the exchange cleared, the host told
                e.process(l.data(), r.data(), 64);
                operations += scope.count();
            }
            if (round % 2 == 0) CHECK(IsolatedModuleProcessor::waitForHostsForTest(5000));  // hits
            else std::this_thread::sleep_for(std::chrono::microseconds(200));             // some miss
        }
    }
    CHECK_EQ(operations, 0u);
}
