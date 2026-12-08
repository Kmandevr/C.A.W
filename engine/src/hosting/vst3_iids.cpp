// The VST3 interface ids the hosting adapter uses beyond those plugin/vst3/caw_vst3_iids.cpp and pluginterfaces' coreiids.cpp define.
//
// pluginterfaces declares each id in its header; one file in a program must define it (Steinberg's public SDK does
// it in vstinitiids.cpp, which C.A.W does not fetch). caw_vst3_sdk already defines the base interfaces, IComponent,
// IAudioProcessor, IProcessContextRequirements, IEditController, IComponentHandler, IParamValueQueue,
// IParameterChanges and IEventList; these are the rest. The hosting tests' raw fixture plug-in compiles this file too.
#include <pluginterfaces/vst/ivstattributes.h>
#include <pluginterfaces/vst/ivsteditcontroller.h>
#include <pluginterfaces/vst/ivsthostapplication.h>
#include <pluginterfaces/vst/ivstmessage.h>

namespace Steinberg {
namespace Vst {
DEF_CLASS_IID(IConnectionPoint)
DEF_CLASS_IID(IMessage)
DEF_CLASS_IID(IAttributeList)
DEF_CLASS_IID(IHostApplication)
DEF_CLASS_IID(IMidiMapping)
}  // namespace Vst
}  // namespace Steinberg
