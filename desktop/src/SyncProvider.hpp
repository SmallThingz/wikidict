#pragma once

#include <QByteArray>
#include <QJsonObject>
#include <QStringList>

// Blocking SyncProvider session. Pin one provider generation for the whole sync pass.
class SyncProvider final {
public:
    SyncProvider();
    QString account() const { return account_; }
    QString device() const { return device_; }
    QStringList devices() const { return devices_; }
    QByteArray get(const QString &key) const;
    void put(const QString &key, const QByteArray &value) const;

private:
    void ensureRegistered() const;
    QJsonValue request(QJsonObject operation, const QString &expected) const;
    QString account_, device_, token_;
    QStringList devices_;
    mutable bool registered_ = false;
    quint16 port_ = 0;
};
