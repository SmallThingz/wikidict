#include "SyncProvider.hpp"
#include <QByteArray>
#include <QString>
#include <chrono>
#include <stdexcept>
#include <string>
#include <thread>

namespace {
void require(bool ok) { if (!ok) throw std::runtime_error("adapter fixture assertion failed"); }
constexpr auto key = "v1/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
QByteArray sample() {
    QByteArray bytes(32768, Qt::Uninitialized);
    for (qsizetype i = 0; i < bytes.size(); ++i) bytes[i] = static_cast<char>(i & 255);
    return bytes;
}
template <typename F>
void expectFailure(F fn, const char *reason) {
    try { fn(); }
    catch (const std::runtime_error &e) {
        if (std::string(e.what()).find(reason) != std::string::npos) return;
        throw;
    }
    throw std::runtime_error("expected failure");
}
}

int main(int argc, char **argv) {
    require(argc == 2);
    const std::string scenario(argv[1]);
    if (scenario == "offline") {
        // A missing neutral endpoint is unavailable. Never connect to the old TCP port.
        expectFailure([] { SyncProvider sync; }, "compatible provider unavailable");
        return 0;
    }
    if (scenario == "cancel-before") {
        std::stop_source stop;
        stop.request_stop();
        expectFailure([&] { SyncProvider sync(stop.get_token()); }, "cancelled");
        return 0;
    }
    std::stop_source stop;
    SyncProvider sync(stop.get_token());
    require(sync.account() == QString(64, 'a'));
    require(sync.device() == QString(64, 'b'));
    require(sync.devices() == QStringList({QString(64, 'b'), QString(64, 'c')}));
    if (scenario == "normal") {
        QString account, local;
        require(sync.bindLearningIdentity(account, local));
        require(account == sync.account() && local == sync.device());
        require(!sync.bindLearningIdentity(account, local));
        local.clear();
        require(sync.bindLearningIdentity(account, local) && local == sync.device());
        QString other(64, 'd');
        expectFailure([&] { sync.bindLearningIdentity(other, local); }, "account or device changed");
        expectFailure([&] { sync.bindLearningIdentity(account, other); }, "account or device changed");
        QString missing;
        expectFailure([&] { sync.bindLearningIdentity(missing, local); }, "account or device changed");
        auto absent = sync.get(key);
        require(absent.isNull());
        auto empty = sync.get(key);
        require(!empty.isNull() && empty.isEmpty());
        require(sync.get(key) == sample());
        sync.put(key, sample());
        sync.put(key, QByteArray("", 0));
        expectFailure([&] { sync.put(key, QByteArray(32769, 'x')); }, "exceeds 32 KiB");
    } else if (scenario == "unknown") {
        expectFailure([&] { sync.put(key, sample()); }, "outcome unknown; not replayed");
    } else if (scenario == "account-change" || scenario == "device-change") {
        expectFailure([&] { (void)sync.get(key); }, "account or device changed");
    } else if (scenario == "cancel-after") {
        require(sync.get(key).isNull());
        std::jthread cancel([&] {
            std::this_thread::sleep_for(std::chrono::milliseconds(300));
            stop.request_stop();
        });
        expectFailure([&] { sync.put(key, sample()); }, "outcome unknown; not replayed");
    } else throw std::runtime_error("unknown fixture");
}
