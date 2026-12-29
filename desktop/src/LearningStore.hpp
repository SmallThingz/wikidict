#pragma once

#include <QHash>
#include <QTimer>
#include <stop_token>
#include <QSettings>
#include <QSet>
#include <QString>
#include <QVector>

inline QString learningKey(const QString &title, const QString &language) {
    return QString::fromLatin1(title.toUtf8().toBase64() + '.' + language.toUtf8().toBase64());
}

struct SavedWord {
    QString key;
    QString title;
    QString language;
    QString kind;
    QString clue;
    QString originRoot;
    QString originEdition;
    qint64 savedAt = 0;
    qint64 lastViewed = 0;
    int views = 0;
};

struct StudyStat {
    int right = 0;
    int wrong = 0;
    qint64 last = 0;
};

struct LearningSettings {
    bool historyEnabled = true;
    int historyLimit = 100000;
    int quizLength = 10;
    QString randomPool = QStringLiteral("all");
    QString theme = QStringLiteral("system");
    bool onlineImages = false;
    QSet<int> expandedTags;
};
class LearningStore final : public QObject {
    Q_OBJECT
public:
    LearningStore();
    ~LearningStore() override { stop_.request_stop(); }
    bool syncEnabled() const { return enabled_; }
    QString syncStatus() const { return status_; }
    void setSyncEnabled(bool enabled);
    void syncNow();

    const QVector<SavedWord> &history() const { return history_; }
    const QVector<SavedWord> &bookmarks() const { return bookmarks_; }
    const QHash<QString, StudyStat> &study() const { return study_; }
    const LearningSettings &settings() const { return settingsValue_; }

    void record(const SavedWord &word);
    bool toggleBookmark(const SavedWord &word);
    void removeHistory(const QString &key);
    void removeBookmark(const QString &key);
    void clearHistory();
    void clearStudy();
    void answer(const QString &key, bool right);

    void setHistoryEnabled(bool value);
    void setHistoryLimit(int value);
    void setQuizLength(int value);
    void setRandomPool(const QString &value);
    void setTheme(const QString &value);
    void setOnlineImages(bool enabled);
    void setExpanded(int tag, bool expanded);

    bool isBookmarked(const QString &key) const;
    QVector<SavedWord> pool(const QVector<SavedWord> &fallback = {}) const;
    int answerCount() const;

signals:
    void synced(bool imagesChanged, bool foldingChanged);
    void syncStatusChanged(const QString &status);

private:
    void load();
    void save(bool local = true);
    void scheduleSync();

    QTimer timer_;
    bool enabled_ = false, syncing_ = false;
    QString status_;
    QHash<QString, QByteArray> heads_;
    std::stop_source stop_;

    QSettings storage_;
    QVector<SavedWord> history_;
    QVector<SavedWord> bookmarks_;
    QHash<QString, StudyStat> study_;
    LearningSettings settingsValue_;
};
