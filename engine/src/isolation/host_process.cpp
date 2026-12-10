// The portable half of the host's control channel (host_process.h): reading one whole, checked frame.
#include "isolation/host_process.h"

namespace caw::isolation {

ControlChannel::Io ControlChannel::readFrame(ControlHeader* header, std::vector<unsigned char>* payload, int timeoutMs,
                                             std::string* error, const std::atomic<bool>* cancel) {
    unsigned char raw[kControlHeaderBytes];
    Io io = readExact(raw, sizeof raw, timeoutMs, cancel);
    if (io != Io::Ok) return io;
    if (!decodeHeader(raw, header, error)) return Io::Error;
    payload->assign(header->payloadBytes, 0);
    // The payload follows its header at once; a peer that stops mid-frame is out of step.
    if (header->payloadBytes) io = readExact(payload->data(), payload->size(), timeoutMs < 0 ? -1 : timeoutMs, cancel);
    if (io == Io::Timeout && error) *error = "control frame: payload cut short";
    return io;
}

ControlChannel::Io ControlChannel::readFrameWithin(ControlHeader* header, std::vector<unsigned char>* payload,
                                                   int firstByteMs, std::string* error) {
    unsigned char raw[kControlHeaderBytes];
    Io io = readExact(raw, 1, firstByteMs);
    if (io != Io::Ok) return io;  // a timeout here read nothing: the channel is still in step
    io = readExact(raw + 1, sizeof raw - 1, -1);
    if (io != Io::Ok) return io;
    if (!decodeHeader(raw, header, error)) return Io::Error;
    payload->assign(header->payloadBytes, 0);
    if (header->payloadBytes) io = readExact(payload->data(), payload->size(), -1);
    return io;
}

std::string HostProcess::handleArg(std::size_t index) { return "\x01handle:" + std::to_string(index); }

}  // namespace caw::isolation
