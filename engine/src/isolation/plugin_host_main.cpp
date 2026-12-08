// caw_plugin_host's entry point: the isolated plug-in host process (plugin_host.h; CAW_ISOLATED_HOST).
#include "isolation/plugin_host.h"

int main(int argc, char** argv) { return caw::isolation::runPluginHost(argc, argv); }
