#include "SyncProvider.hpp"

#include <QDeadlineTimer>
#include <QDir>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QNetworkProxy>
#include <QTcpSocket>
#include <QtEndian>
#include <stdexcept>
#include <sys/stat.h>
#include <unistd.h>

namespace {
const QString app = QStringLiteral("app.smallthingz.dict");
const QString resource = QStringLiteral("account-only-v1:learning-v1");
constexpr int maxValue = 32 * 1024; // Same page size as the Android Binder client.
constexpr int maxFrame = 16 * 1024 * 1024;

void require(bool ok) {
    if (!ok) throw std::runtime_error("Sync provider unavailable or invalid reply");
}

bool isHexId(const QString &s) {
    return s.size() == 64 && QByteArray::fromHex(s.toLatin1()).toHex() == s.toLatin1().toLower();
}
}

SyncProvider::SyncProvider() {
    auto base = qEnvironmentVariable("XDG_RUNTIME_DIR");
    if (!QDir::isAbsolutePath(base)) base = qEnvironmentVariable("XDG_CONFIG_HOME");
    if (!QDir::isAbsolutePath(base)) base = QDir::homePath() + "/.config";
    QFile file(base + "/centeral/endpoint.json");
    struct stat st{};
    require(file.open(QIODevice::ReadOnly) && fstat(file.handle(), &st) == 0 &&
            S_ISREG(st.st_mode) && st.st_uid == geteuid() && !(st.st_mode & 0077) && st.st_size <= 4096);
    const auto endpoint = QJsonDocument::fromJson(file.read(4096)).object();
    const int port = endpoint["port"].toInt();
    token_ = endpoint["token"].toString();
    require(port > 0 && port <= 65535 && isHexId(token_));
    port_ = port;
    account_ = request({{"operation","get_identity"}}, "identity")["public_key"].toString();
    require(isHexId(account_));
    const auto roster = request({{"operation","list_app_data_devices"}}, "devices").toArray();
    for (const QJsonValue member : roster) {
        const auto id = member["id"].toString();
        require(isHexId(id) && member["current"].isBool() && member["revoked"].isBool());
        if (member["current"].toBool()) {
            require(device_.isEmpty() && !member["revoked"].toBool());
            device_ = id;
        }
        if (!member["revoked"].toBool()) devices_.append(id);
    }
    require(!device_.isEmpty() && devices_.size() <= 128 && !devices_.removeDuplicates());
}

// The caller can check its local account binding before any registration.
void SyncProvider::ensureRegistered() const {
    if (registered_) return;
    const auto record = request({{"operation","register_app"}, {"display_name","WikiDict"},
                                 {"protocols",QJsonArray{}}}, "app");
    require(record["id"] == app);
    const QJsonObject scope{{"centeral.access_scope","account_only_v1"}};
    const auto data = request({{"operation","register_resource"}, {"id",resource}, {"kind","key_value"},
                               {"display_name","Learning"}, {"metadata",scope}}, "resource");
    require(data["key"]["app_id"] == app && data["key"]["resource_id"] == resource &&
            data["kind"] == "key_value" && data["metadata"]["centeral.access_scope"] == scope["centeral.access_scope"]);
    registered_ = true;
}

QJsonValue SyncProvider::request(QJsonObject operation, const QString &expected) const {
    // centeral-sdk uses one length-prefixed JSON envelope per loopback connection.
    const auto body = QJsonDocument(QJsonObject{{"token",token_}, {"app_id",app},
                                                {"request",operation}}).toJson(QJsonDocument::Compact);
    require(body.size() <= maxFrame);
    const auto size = qToBigEndian(quint32(body.size()));
    QTcpSocket socket;
    socket.setProxy(QNetworkProxy::NoProxy);
    socket.setReadBufferSize(maxFrame + 4);
    QDeadlineTimer deadline(10000);
    socket.connectToHost(QHostAddress::LocalHost, port_);
    require(socket.waitForConnected(deadline.remainingTime()));
    require(socket.write(reinterpret_cast<const char *>(&size), 4) == 4 && socket.write(body) == body.size());
    while (socket.bytesToWrite()) require(socket.waitForBytesWritten(deadline.remainingTime()));
    const auto read = [&](quint32 length) {
        while (socket.bytesAvailable() < length) require(socket.waitForReadyRead(deadline.remainingTime()));
        return socket.read(length);
    };
    const auto length = qFromBigEndian<quint32>(read(4).constData());
    require(length && length <= maxFrame);
    const auto reply = QJsonDocument::fromJson(read(length)).object();
    require(reply["result"] == expected);
    return reply["data"];
}

QByteArray SyncProvider::get(const QString &key) const {
    ensureRegistered();
    const auto data = request({{"operation","kv_get"}, {"resource_id",resource}, {"key",key}}, "value");
    if (data.isNull()) return {};
    require(data.isArray());
    const auto array = data.toArray();
    require(array.size() <= maxValue);
    QByteArray value;
    value.reserve(array.size());
    for (const auto byte : array) {
        const int n = byte.toInt(-1);
        require(n >= 0 && n <= 255);
        value.append(char(n));
    }
    return value;
}

void SyncProvider::put(const QString &key, const QByteArray &value) const {
    require(value.size() <= maxValue);
    ensureRegistered();
    QJsonArray bytes;
    for (unsigned char byte : value) bytes.append(int(byte));
    request({{"operation","kv_put"}, {"resource_id",resource}, {"key",key}, {"value",bytes}}, "applied");
}
