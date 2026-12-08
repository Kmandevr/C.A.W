// The portable half of the host wake (wake.h): the waiting handshake; the system calls are in engine/platform/.
#include "isolation/wake.h"

#include <chrono>
#include <thread>

namespace caw::isolation {

namespace {

bool blockWaiting(const RingControl* c) noexcept {
    // A timing hint only: the consumer's checks are in BlockConsumer.
    return c->writeSeq.load(std::memory_order_acquire) != c->readSeq.load(std::memory_order_relaxed);
}

}  // namespace

void Waker::notify() noexcept {
    if (mode_.load(std::memory_order_relaxed) != WakeMode::Signal || !control_ || !event_) return;
    // Sequentially consistent with Waiter::wait's flag store and wake-word load (store, then load, on each side):
    // either the host sees the new wake word or this sees its waiting flag, so a wake is never lost.
    control_->wakeWord.fetch_add(1, std::memory_order_seq_cst);
    if (control_->consumerWaiting.load(std::memory_order_seq_cst) != 0) {
        event_->signal(&control_->wakeWord);
        signals_.store(signals_.load(std::memory_order_relaxed) + 1, std::memory_order_relaxed);
    }
}

void Waiter::wait(uint32_t token, uint32_t timeoutUs) noexcept {
    if (mode_ == WakeMode::Signal && event_ && WakeEvent::supported()) {
        control_->consumerWaiting.store(1, std::memory_order_seq_cst);
        if (control_->wakeWord.load(std::memory_order_seq_cst) == token && !blockWaiting(control_))
            event_->wait(&control_->wakeWord, token, timeoutUs);
        control_->consumerWaiting.store(0, std::memory_order_relaxed);
        return;
    }
    if (backoffMaxUs_) {
        const auto now = std::chrono::steady_clock::now();
        if (!idle_) {
            idle_ = true;
            idleSince_ = now;
        } else if (now - idleSince_ >= std::chrono::microseconds(backoffAfterUs_)) {
            if (blockWaiting(control_)) return;
            backoffUs_ = backoffUs_ ? backoffUs_ * 2 : (sleepUs_ ? sleepUs_ : 50);
            if (backoffUs_ > backoffMaxUs_) backoffUs_ = backoffMaxUs_;
            std::this_thread::sleep_for(std::chrono::microseconds(backoffUs_ < timeoutUs ? backoffUs_ : timeoutUs));
            return;
        }
    }
    for (uint32_t i = 0; i < spins_; ++i) {
        if (blockWaiting(control_)) return;
        std::this_thread::yield();
    }
    const uint32_t sleepUs = sleepUs_ < timeoutUs ? sleepUs_ : timeoutUs;
    if (sleepUs) std::this_thread::sleep_for(std::chrono::microseconds(sleepUs));
}

}  // namespace caw::isolation
