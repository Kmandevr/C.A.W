// A library a test VST3 bundle needs from its own folder (the plug-in loader's sibling preload test).
extern "C" __attribute__((visibility("default"))) int caw_loader_sibling_value() { return 42; }
