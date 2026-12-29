#include "LearningStore.hpp"
#include "MySync.hpp"

#include <QCryptographicHash>
#include <QDateTime>
#include <QFutureWatcher>
#include <QtConcurrent/QtConcurrentRun>
#include <algorithm>
#include <memory>
#include <stdexcept>
#include <zlib.h>

extern "C" uint8_t *wd_merge(const uint8_t *, size_t, size_t *);
extern "C" void wd_free(uint8_t *, size_t);

namespace {
constexpr int pageSize = 24576, maxPacked = 32 << 20, maxRaw = 128 << 20;
using Heads = QHash<QString, QByteArray>;
using Words = QVector<SavedWord>;

void check(bool valid) {
    if (!valid) throw std::runtime_error("Invalid MySync data");
}

QByteArray digest(const QByteArray &data) {
    return QCryptographicHash::hash(data, QCryptographicHash::Sha256).toHex();
}

QByteArray unpack(const QByteArray &data) {
    for (uLongf capacity = 65536; capacity <= maxRaw; capacity *= 2) {
        QByteArray out(capacity, Qt::Uninitialized);
        auto length = capacity;
        int result = uncompress(reinterpret_cast<Bytef *>(out.data()), &length,
                                reinterpret_cast<const Bytef *>(data.constData()), data.size());
        if (result == Z_OK) { out.resize(length); return out; }
        check(result == Z_BUF_ERROR);
    }
    throw std::runtime_error("MySync snapshot too large");
}

QByteArray fetch(MySync &sync, const QString &key, const QByteArray &head, std::stop_token stop) {
    const auto hash = head.left(64);
    const auto size = head.mid(65).toInt();
    check(hash.size() == 64 && QByteArray::fromHex(hash).toHex() == hash &&
          size > 0 && size <= maxPacked && head == hash + ' ' + QByteArray::number(size));
    QByteArray packed;
    const auto path = key + '/' + QString::fromLatin1(hash) + '/';
    for (int offset = 0; offset < size; offset += pageSize) {
        check(!stop.stop_requested());
        const auto page = sync.get(path + QString::number(offset / pageSize));
        check(page.size() == std::min(pageSize, size - offset));
        packed += page;
    }
    check(digest(packed) == hash);
    return unpack(packed);
}

struct Snapshot {
    Words history, bookmarks;
    QHash<QString, StudyStat> study;
    LearningSettings settings;
    qint64 clearHistory, clearScores;

    QByteArray rows() const {
        QByteArray data;
        auto add = [&](QByteArray key, qint64 time, QByteArray value) {
            data += key + ' ' + QByteArray::number(time) + ' ' + value + '\n';
        };
        auto words = [&](char type, const Words &list) {
            for (const auto &word : list)
                add(type + word.key.toLatin1(), type == 'H' ? word.lastViewed : word.savedAt,
                    QByteArray::number(word.views) + ':' + word.clue.toUtf8().toBase64());
        };
        words('H', history);
        words('B', bookmarks);
        for (auto it = study.cbegin(); it != study.cend(); ++it)
            add('S' + it.key().toLatin1(), it->last, QByteArray::number(it->right) + ':' + QByteArray::number(it->wrong));
        if (clearHistory) add("XH", clearHistory, "1");
        if (clearScores) add("XS", clearScores, "1");
        add("PhistoryLimit", settings.historyLimit != 100000, QByteArray::number(settings.historyLimit));
        add("PquizLength", settings.quizLength != 10, QByteArray::number(settings.quizLength));
        add("PrandomPool", settings.randomPool != "all", settings.randomPool.toLatin1());
        add("PdarkMode", settings.theme != "system", settings.theme.toLatin1());
        add("PhistoryEnabled", !settings.historyEnabled, settings.historyEnabled ? "true" : "false");
        add("PonlineImages", settings.onlineImages, settings.onlineImages ? "true" : "false");
        for (int tag = 3; tag <= 14; ++tag) {
            const bool expanded = settings.expandedTags.contains(tag);
            add("Pcollapse" + QByteArray::number(tag), expanded, expanded ? "false" : "true");
        }
        return data;
    }

    void setting(const QByteArray &key, const QByteArray &value) {
        if (key == "PhistoryLimit") settings.historyLimit = std::clamp(value.toInt(),100,100000);
        else if (key == "PquizLength") settings.quizLength = std::clamp(value.toInt(),3,50);
        else if (key == "PrandomPool") settings.randomPool = QString::fromLatin1(value);
        else if (key == "PdarkMode") settings.theme = QString::fromLatin1(value);
        else if (key == "PhistoryEnabled") settings.historyEnabled = value == "true";
        else if (key == "PonlineImages") settings.onlineImages = value == "true";
        else if (key.startsWith("Pcollapse") && value == "false") settings.expandedTags.insert(key.mid(9).toInt());
    }

    void parse(const QByteArray &data) {
        QHash<QString, const SavedWord *> originals;
        for (const auto &word : std::as_const(history)) originals.insert(word.key, &word);
        for (const auto &word : std::as_const(bookmarks)) originals.insert(word.key, &word);
        Snapshot next{};
        qsizetype start = 0;
        while (start < data.size()) {
            const auto end = data.indexOf('\n', start);
            check(end > start);
            const auto line = data.mid(start, end - start);
            start = end + 1;
            const auto a = line.indexOf(' '), b = line.indexOf(' ', a + 1);
            check(a > 0 && b > a);
            const auto key = line.left(a), value = line.mid(b + 1);
            const auto time = line.mid(a + 1, b - a - 1).toLongLong();
            if (key == "XH") next.clearHistory = time;
            else if (key == "XS") next.clearScores = time;
            else if (key[0] == 'P') next.setting(key, value);
            else if (value != "-") {
                const auto split = value.indexOf(':');
                check(split > 0);
                if (key[0] == 'S') {
                    const auto at = key.indexOf('@');
                    check(at > 1);
                    auto &score = next.study[QString::fromLatin1(key.mid(1, at - 1))];
                    score.right += value.first(split).toInt();
                    score.wrong += value.mid(split + 1).toInt();
                    score.last = std::max(score.last, time);
                } else {
                    const auto dot = key.indexOf('.');
                    check((key[0] == 'H' || key[0] == 'B') && dot > 1);
                    SavedWord word;
                    word.key = QString::fromLatin1(key.mid(1));
                    if (auto saved = originals.value(word.key)) word = *saved;
                    else {
                        word.title = QString::fromUtf8(QByteArray::fromBase64(key.mid(1, dot - 1)));
                        word.language = QString::fromUtf8(QByteArray::fromBase64(key.mid(dot + 1)));
                        word.kind = "language";
                    }
                    word.clue = QString::fromUtf8(QByteArray::fromBase64(value.mid(split + 1)));
                    word.views = value.first(split).toInt();
                    if (key[0] == 'H') { word.lastViewed = time; next.history.append(word); }
                    else { word.savedAt = time; next.bookmarks.append(word); }
                }
            }
        }
        std::sort(next.history.begin(), next.history.end(), [](const auto &a, const auto &b){ return a.lastViewed > b.lastViewed; });
        std::sort(next.bookmarks.begin(), next.bookmarks.end(), [](const auto &a, const auto &b){ return a.savedAt > b.savedAt; });
        if (next.history.size() > next.settings.historyLimit) next.history.resize(next.settings.historyLimit);
        *this = std::move(next);
    }
};

struct Pass {
    QString account;
    Heads heads;
    QByteArray packed;
    Snapshot values;
    qint64 changed;
    bool updated = false;
    std::unique_ptr<MySync> provider{};

    void run(std::stop_token stop) {
        provider = std::make_unique<MySync>();
        auto &sync = *provider;
        if (account.isEmpty()) { account = sync.account(); return; }
        check(account == sync.account() && !stop.stop_requested());
        Heads current;
        for (const auto &id : sync.devices()) {
            check(!stop.stop_requested());
            const QString key = "v1/" + id;
            current.insert(key, sync.get(key));
        }
        if (heads == current) return;
        const auto previous = packed.isEmpty() ? QByteArray() : unpack(packed);
        QByteArray input = sync.device().toLatin1() + ' ' + QByteArray::number(changed) + '\n';
        input += previous;
        input += '\0';
        input += values.rows();
        input += '\0';
        const auto offset = input.size();
        const auto oldHead = digest(packed) + ' ' + QByteArray::number(packed.size());
        QSet<QByteArray> seen;
        for (auto it = current.cbegin(); it != current.cend(); ++it) {
            if (it.value().isEmpty() || it.value() == oldHead || seen.contains(it.value())) continue;
            seen.insert(it.value());
            input += fetch(sync, it.key(), it.value(), stop);
            check(input.size() - offset <= maxRaw);
        }
        size_t size = 0;
        auto *raw = wd_merge(reinterpret_cast<const uint8_t *>(input.constData()), input.size(), &size);
        check(raw != nullptr);
        auto release = [size](uint8_t *p){ wd_free(p, size); };
        std::unique_ptr<uint8_t, decltype(release)> result(raw, release);
        check(size > 0 && size <= maxRaw && !stop.stop_requested());
        const auto merged = QByteArray::fromRawData(reinterpret_cast<char *>(raw), size);
        updated = merged != previous;
        if (updated) {
            values.parse(merged);
            packed = qCompress(merged, 6).mid(4);
            check(!packed.isEmpty() && packed.size() <= maxPacked);
        }
        heads = std::move(current);
    }

    void publish(std::stop_token stop) {
        auto &sync = *provider;
        const QString own = "v1/" + sync.device();
        const auto hash = digest(packed);
        const auto head = hash + ' ' + QByteArray::number(packed.size());
        if (head != heads.value(own)) {
            const auto path = own + '/' + QString::fromLatin1(hash) + '/';
            for (int i = 0; i < packed.size(); i += pageSize) {
                check(!stop.stop_requested());
                sync.put(path + QString::number(i / pageSize), packed.mid(i, pageSize));
            }
            check(!stop.stop_requested() && sync.get(own) == heads.value(own));
            sync.put(own, head);
            heads[own] = head;
        }
    }
};
}

void LearningStore::scheduleSync() {
    storage_.setValue("sync/changed", QDateTime::currentMSecsSinceEpoch());
    heads_.clear();
    if (!enabled_) return;
    stop_.request_stop();
    timer_.start(1500);
}

void LearningStore::setSyncEnabled(bool enabled) {
    enabled_ = enabled;
    storage_.setValue("sync/enabled", enabled);
    if (enabled) syncNow();
    else {
        stop_.request_stop();
        timer_.stop();
        status_.clear();
        emit syncStatusChanged(status_);
    }
}

void LearningStore::syncNow() {
    if (!enabled_ || syncing_) return;
    timer_.stop();
    syncing_ = true;
    status_ = tr("Syncing");
    emit syncStatusChanged(status_);
    stop_ = std::stop_source();
    auto task = std::make_shared<Pass>(Pass{
        storage_.value("sync/account").toString(), heads_, storage_.value("sync/packed").toByteArray(),
        {history_, bookmarks_, study_, settingsValue_, storage_.value("sync/clearHistory").toLongLong(),
         storage_.value("sync/clearScores").toLongLong()}, storage_.value("sync/changed").toLongLong()});
    auto *watch = new QFutureWatcher<bool>(this);
    auto next = [this, task](bool ok) {
        syncing_ = false;
        if (!enabled_) return;
        if (stop_.stop_requested()) { timer_.start(1500); return; }
        timer_.start(60000);
        if (ok) heads_ = std::move(task->heads);
        status_ = ok ? tr("Synced") : tr("Unavailable");
        emit syncStatusChanged(status_);
    };
    connect(watch, &QFutureWatcher<bool>::finished, this, [this, watch, task, next] {
        watch->deleteLater();
        if (stop_.stop_requested() || !watch->result()) return next(false);
        if (task->heads.isEmpty()) {
            storage_.setValue("sync/account", task->account);
            storage_.sync();
            if (storage_.status() != QSettings::NoError) return next(false);
            syncing_ = false;
            timer_.start(0);
            return;
        }
        if (task->updated) {
            auto &v = task->values;
            const bool images = settingsValue_.onlineImages != v.settings.onlineImages;
            const bool folds = settingsValue_.expandedTags != v.settings.expandedTags;
            history_ = std::move(v.history);
            bookmarks_ = std::move(v.bookmarks);
            study_ = std::move(v.study);
            settingsValue_ = std::move(v.settings);
            storage_.setValue("sync/clearHistory", v.clearHistory);
            storage_.setValue("sync/clearScores", v.clearScores);
            storage_.setValue("sync/packed", task->packed);
            save(false);
            emit synced(images, folds);
        } else if (heads_ == task->heads) return next(true);
        // Persist the local score baseline before publishing the device's new head.
        storage_.sync();
        if (storage_.status() != QSettings::NoError) return next(false);
        auto *upload = new QFutureWatcher<bool>(this);
        connect(upload, &QFutureWatcher<bool>::finished, this, [upload, next] {
            upload->deleteLater();
            next(upload->result());
        });
        upload->setFuture(QtConcurrent::run([task, stop = stop_.get_token()] {
            try { task->publish(stop); return true; }
            catch (const std::exception &) { return false; }
        }));
    });
    watch->setFuture(QtConcurrent::run([task, stop = stop_.get_token()] {
        try { task->run(stop); return true; }
        catch (const std::exception &) { return false; }
    }));
}
