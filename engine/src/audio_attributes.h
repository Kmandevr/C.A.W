// What C.A.W tells Android's audio system about its streams (usage, content type, input preset), pure so a test can read it.
#pragma once

namespace caw {

// Portable names for the AAudio attributes; audio_miniaudio.cpp maps them to miniaudio's aaudio config
// (ma_aaudio_usage, ma_aaudio_content_type, ma_aaudio_input_preset). Nothing here touches the audio thread.
enum class StreamUsage { Media, Game };
enum class StreamContent { Music, Unset };
enum class InputPreset { Unprocessed, VoiceRecognition };

struct OutputAttributes {
    StreamUsage usage;
    StreamContent content;
};

// [Fact, developer.android.com/ndk/reference/group/audio, read 2026-12-04] AAudio's output attributes; C.A.W plays
// music, so MEDIA/MUSIC (not GAME: games' usage may get game-specific system effects, [Assumption]).
constexpr OutputAttributes outputAttributes() noexcept { return {StreamUsage::Media, StreamContent::Music}; }

// Recording is sound capture, not speech: no preset processing where the device offers UNPROCESSED. Where
// AAudio lacks setInputPreset (below API 28) miniaudio leaves the default.
constexpr InputPreset inputPreset() noexcept { return InputPreset::Unprocessed; }

}  // namespace caw
