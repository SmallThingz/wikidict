#include "SyncProvider.hpp"

#include <QByteArrayView>
#include <stdexcept>
#include <string>

namespace {
constexpr auto resource = "learning-v1";
constexpr auto label = "Learning";
constexpr qsizetype maxValue = 32 * 1024; // Same bound as the Android client.

mysync_slice slice(QByteArrayView bytes) {
    return {bytes.isEmpty() ? nullptr : reinterpret_cast<const uint8_t *>(bytes.data()),
            static_cast<size_t>(bytes.size())};
}

[[noreturn]] void fail(const char *operation, const char *reason) {
    throw std::runtime_error(std::string("MySync ") + operation + ": " + reason);
}

void check(mysync_status status, const char *operation) {
    switch (status) {
    case MYSYNC_OK: return;
    case MYSYNC_ABSENT: fail(operation, "unexpected absent resource");
    case MYSYNC_REJECTED: fail(operation, "provider rejected the request");
    case MYSYNC_UNKNOWN: fail(operation, "operation outcome unknown; not replayed");
    case MYSYNC_UNAVAILABLE: fail(operation, "compatible provider unavailable");
    case MYSYNC_INVALID: fail(operation, "invalid request or response");
    case MYSYNC_CANCELLED: fail(operation, "cancelled");
    case MYSYNC_ACCOUNT_CHANGED: fail(operation, "provider account or device changed");
    case MYSYNC_BUSY: fail(operation, "cancellation token already used");
    case MYSYNC_INTERNAL: fail(operation, "client failure");
    default: fail(operation, "unrecognized client result");
    }
}

// The ABI's cancellation tokens are one-use. A separate token is needed for every call,
// including lazy registration; its callback must be retired before freeing the token.
class CallCancellation {
    struct Request {
        mysync_cancel *token;
        void operator()() const noexcept { if (token) mysync_v1_cancel_request(token); }
    };
    std::unique_ptr<mysync_cancel, decltype(&mysync_v1_cancel_free)> token_;
    std::stop_callback<Request> callback_;

public:
    explicit CallCancellation(std::stop_token stop)
        : token_(mysync_v1_cancel_new(), mysync_v1_cancel_free),
          callback_(stop, Request{token_.get()}) {
        if (!token_) fail("cancel setup", "could not allocate cancellation token");
    }
    mysync_cancel *get() const { return token_.get(); }
};
}

SyncProvider::SyncProvider(std::stop_token stop) : stop_(stop) {
    if (mysync_v1_abi_version() != 1) fail("session", "incompatible client ABI");
    mysync_identity identity{};
    mysync_client *raw = nullptr;
    {
        CallCancellation cancel(stop_);
        const auto status = mysync_v1_client_open(cancel.get(), &raw, &identity);
        client_.reset(raw);
        check(status, "open session");
    }
    if (!client_) fail("open session", "missing client handle");
    account_ = QString::fromLatin1(reinterpret_cast<const char *>(identity.account), 64);
    device_ = QString::fromLatin1(reinterpret_cast<const char *>(identity.device), 64);

    mysync_roster *rawRoster = nullptr;
    CallCancellation cancel(stop_);
    const auto status = mysync_v1_roster(client_.get(), cancel.get(), &rawRoster);
    std::unique_ptr<mysync_roster, decltype(&mysync_v1_roster_free)> roster(rawRoster, mysync_v1_roster_free);
    check(status, "read device roster");
    if (!roster || mysync_v1_roster_len(roster.get()) < 1 || mysync_v1_roster_len(roster.get()) > 128)
        fail("read device roster", "invalid device count");
    const auto count = mysync_v1_roster_len(roster.get());
    for (size_t i = 0; i < count; ++i) {
        uint8_t id[64];
        check(mysync_v1_roster_id(roster.get(), i, id), "read device id");
        devices_.append(QString::fromLatin1(reinterpret_cast<const char *>(id), 64));
    }
    if (devices_.count(device_) != 1 || devices_.removeDuplicates() != 0)
        fail("read device roster", "invalid current device");
}

bool SyncProvider::bindLearningIdentity(QString &account, QString &device) const {
    if ((account.isEmpty() && !device.isEmpty()) ||
        (!account.isEmpty() && account != account_) ||
        (!device.isEmpty() && device != device_))
        fail("learning identity", "provider account or device changed");
    if (!account.isEmpty() && !device.isEmpty()) return false;
    account = account_;
    device = device_;
    return true;
}

// Delay resource registration until LearningSync has verified the saved account and device.
void SyncProvider::ensureRegistered() const {
    if (registered_) return;
    CallCancellation cancel(stop_);
    check(mysync_v1_resource_register(client_.get(), cancel.get(), slice(resource), slice(label)),
          "register learning resource");
    registered_ = true;
}

QByteArray SyncProvider::get(const QString &key) const {
    ensureRegistered();
    const auto utf8 = key.toUtf8();
    CallCancellation cancel(stop_);
    mysync_buffer *raw = nullptr;
    const auto status = mysync_v1_resource_get(client_.get(), cancel.get(), slice(resource), slice(utf8), &raw);
    std::unique_ptr<mysync_buffer, decltype(&mysync_v1_buffer_free)> value(raw, mysync_v1_buffer_free);
    if (status == MYSYNC_ABSENT) return {}; // null; a successfully read empty value is non-null.
    check(status, "read learning data");
    if (!value || mysync_v1_buffer_len(value.get()) > static_cast<size_t>(maxValue))
        fail("read learning data", "invalid value length");
    const auto size = static_cast<qsizetype>(mysync_v1_buffer_len(value.get()));
    if (!size) return QByteArray("", 0);
    const auto *bytes = mysync_v1_buffer_data(value.get());
    if (!bytes) fail("read learning data", "missing value bytes");
    return QByteArray(reinterpret_cast<const char *>(bytes), size);
}

void SyncProvider::put(const QString &key, const QByteArray &value) const {
    if (value.size() > maxValue) fail("write learning data", "value exceeds 32 KiB");
    ensureRegistered();
    const auto utf8 = key.toUtf8();
    CallCancellation cancel(stop_);
    check(mysync_v1_resource_put(client_.get(), cancel.get(), slice(resource), slice(utf8), slice(value)),
          "write learning data");
}
