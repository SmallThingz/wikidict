#pragma once

#include <QByteArray>
#include <QStringList>
#include <memory>
#include <stop_token>
#include <mysync.h>

// Blocking session. The client pins the provider generation and account for the whole pass.
class SyncProvider final {
public:
    explicit SyncProvider(std::stop_token stop = {});
    QString account() const { return account_; }
    QString device() const { return device_; }
    QStringList devices() const { return devices_; }
    // Capture a missing durable binding only after verifying every retained identity.
    bool bindLearningIdentity(QString &account, QString &device) const;
    QByteArray get(const QString &key) const;
    void put(const QString &key, const QByteArray &value) const;

private:
    void ensureRegistered() const;
    std::stop_token stop_;
    std::unique_ptr<mysync_client, decltype(&mysync_v1_client_free)> client_{nullptr, mysync_v1_client_free};
    QString account_, device_;
    QStringList devices_;
    mutable bool registered_ = false;
};
