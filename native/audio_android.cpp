// audio_android.cpp — Oboe implementation of audio_backend.h.
//
// Low-latency, exclusive-if-available, stereo int16 output. The emulation
// thread fills a PcmRing; Oboe's high-priority callback drains it. Underruns
// are filled by fading the last frame to silence (never garbage), and device
// changes (headphones, Bluetooth) are handled by reopening the stream.

#include "audio_backend.h"
#include "pcm_ring.h"

#include <oboe/Oboe.h>

#include <atomic>
#include <cstring>
#include <mutex>

namespace {

class OboeBackend : public oboe::AudioStreamDataCallback,
                    public oboe::AudioStreamErrorCallback {
public:
	bool open(int preferredRate, unsigned channels) {
		channels_ = channels;
		preferredRate_ = preferredRate;
		if (!pcm_ring_init(&ring_, kRingFrames, channels)) {
			return false;
		}
		ringReady_ = true;
		if (openStream() != oboe::Result::OK) {
			return false;
		}
		return true;
	}

	void close() {
		pause();
		{
			std::lock_guard<std::mutex> lock(streamMutex_);
			if (stream_) {
				stream_->close();
				stream_.reset();
			}
		}
		if (ringReady_) {
			pcm_ring_deinit(&ring_);
			ringReady_ = false;
		}
		rate_ = 0;
	}

	int start() {
		std::lock_guard<std::mutex> lock(streamMutex_);
		started_ = true;
		if (stream_) {
			stream_->requestStart();
		}
		return 0;
	}

	void pause() {
		std::lock_guard<std::mutex> lock(streamMutex_);
		started_ = false;
		if (stream_) {
			stream_->requestStop();
		}
	}

	int rate() const { return rate_; }
	PcmRing* ring() { return &ring_; }
	size_t fill() { return pcm_ring_available(&ring_); }
	unsigned underruns() const { return underruns_.load(std::memory_order_relaxed); }

	// --- Oboe callbacks -------------------------------------------------------
	oboe::DataCallbackResult onAudioReady(oboe::AudioStream*, void* audioData,
			int32_t numFrames) override {
		int16_t* out = static_cast<int16_t*>(audioData);
		size_t got = pcm_ring_read(&ring_, out, (size_t) numFrames);
		if (got < (size_t) numFrames) {
			underruns_.fetch_add(1, std::memory_order_relaxed);
			fillUnderrun(out, got, (size_t) numFrames);
		} else {
			std::memcpy(lastFrame_, &out[(got - 1) * channels_],
					channels_ * sizeof(int16_t));
		}
		return oboe::DataCallbackResult::Continue;
	}

	void onErrorAfterClose(oboe::AudioStream*, oboe::Result error) override {
		// Typically Disconnected: a device was plugged/unplugged. Reopen.
		if (error == oboe::Result::ErrorDisconnected) {
			std::lock_guard<std::mutex> lock(streamMutex_);
			if (stream_) {
				stream_->close();
				stream_.reset();
			}
			if (openStreamLocked() == oboe::Result::OK && started_ && stream_) {
				stream_->requestStart();
			}
		}
	}

private:
	static constexpr size_t kRingFrames = 8192; // ~170 ms at 48 kHz

	// Fade the last frame to silence over the missing frames to avoid clicks.
	void fillUnderrun(int16_t* out, size_t got, size_t numFrames) {
		size_t missing = numFrames - got;
		for (size_t i = 0; i < missing; ++i) {
			float fade = 1.0f - (float) (i + 1) / (float) missing;
			for (unsigned c = 0; c < channels_; ++c) {
				out[(got + i) * channels_ + c] =
						(int16_t) (lastFrame_[c] * fade);
			}
		}
		std::memset(lastFrame_, 0, sizeof(lastFrame_));
	}

	oboe::Result openStream() {
		std::lock_guard<std::mutex> lock(streamMutex_);
		return openStreamLocked();
	}

	oboe::Result openStreamLocked() {
		oboe::AudioStreamBuilder builder;
		builder.setDirection(oboe::Direction::Output)
				->setPerformanceMode(oboe::PerformanceMode::LowLatency)
				->setSharingMode(oboe::SharingMode::Exclusive)
				->setFormat(oboe::AudioFormat::I16)
				->setChannelCount((int) channels_)
				->setFormatConversionAllowed(true)
				->setSampleRateConversionQuality(oboe::SampleRateConversionQuality::Medium)
				->setDataCallback(this)
				->setErrorCallback(this);
		if (preferredRate_ > 0) {
			builder.setSampleRate(preferredRate_);
		}
		oboe::Result result = builder.openStream(stream_);
		if (result == oboe::Result::OK && stream_) {
			rate_ = stream_->getSampleRate();
		}
		return result;
	}

	PcmRing ring_{};
	bool ringReady_ = false;
	unsigned channels_ = 2;
	int preferredRate_ = 0;
	std::atomic<int> rate_{0};
	std::atomic<unsigned> underruns_{0};
	bool started_ = false;
	int16_t lastFrame_[8] = {0};
	std::shared_ptr<oboe::AudioStream> stream_;
	std::mutex streamMutex_;
};

} // namespace

// The C interface just wraps OboeBackend.
struct AudioBackend {
	OboeBackend impl;
};

extern "C" {

AudioBackend* audio_backend_create(void) {
	return new (std::nothrow) AudioBackend();
}

void audio_backend_destroy(AudioBackend* ab) {
	if (!ab) {
		return;
	}
	ab->impl.close();
	delete ab;
}

int audio_backend_open(AudioBackend* ab, int preferred_rate, unsigned channels) {
	if (!ab || !ab->impl.open(preferred_rate, channels)) {
		return -1;
	}
	return ab->impl.rate();
}

void audio_backend_close(AudioBackend* ab) {
	if (ab) {
		ab->impl.close();
	}
}

int audio_backend_start(AudioBackend* ab) {
	return ab ? ab->impl.start() : -1;
}

void audio_backend_pause(AudioBackend* ab) {
	if (ab) {
		ab->impl.pause();
	}
}

int audio_backend_rate(const AudioBackend* ab) {
	return ab ? ab->impl.rate() : 0;
}

size_t audio_backend_capacity(AudioBackend* ab) {
	return ab ? ab->impl.ring()->cap_frames : 0;
}

size_t audio_backend_write(AudioBackend* ab, const int16_t* frames, size_t count) {
	return ab ? pcm_ring_write(ab->impl.ring(), frames, count) : 0;
}

size_t audio_backend_wait_space(AudioBackend* ab, size_t min_free, int timeout_ms) {
	return ab ? pcm_ring_wait_space(ab->impl.ring(), min_free, timeout_ms) : 0;
}

void audio_backend_flush(AudioBackend* ab) {
	if (ab) {
		pcm_ring_clear(ab->impl.ring());
	}
}

size_t audio_backend_fill(AudioBackend* ab) {
	return ab ? ab->impl.fill() : 0;
}

unsigned audio_backend_underruns(AudioBackend* ab) {
	return ab ? ab->impl.underruns() : 0;
}

} // extern "C"
