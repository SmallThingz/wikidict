#pragma once

#include <QByteArray>
#include <QList>
#include <QSet>
#include <QString>
#include <QUrl>
#include <atomic>
#include <functional>
#include <memory>
#include <optional>
#include <stdexcept>

class QTemporaryDir;
class QFile;

namespace LibraryStorage {
// A failed rollback left the installed root different from its prior state.
class UnrestoredMutation final : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};
inline constexpr qint64 MaxDownloadBytes = 32LL * 1024 * 1024 * 1024;
inline constexpr qint64 SpaceReserve = 32LL * 1024 * 1024;

struct SectionSelection {
    int mask = -1;
    QByteArray header;
};
struct Dictionary {
    QString heading;
    QString kind;
    QString path;
    qint64 bytes = 0;
    qint64 words = -1;
    QByteArray sha256;
    QString definitionLanguage = {};
    QByteArray catalogueHash = {};
    SectionSelection sections = {};
};
inline const QString Release = QStringLiteral("https://github.com/SmallThingz/wikidict/releases/download/wiktionaries-kaikki-20261030/");
inline const QString DefaultCatalog = Release + QStringLiteral("dictionaries-v3.list");
inline const QString UpdateIndex = Release + QStringLiteral("updates-v1.list");
inline const QUrl UpdateData{Release + QStringLiteral("updates-v1.bin")};
inline constexpr int CatalogLimit = 12 * 1024 * 1024;
inline constexpr int SectionHeaderBytes = 14 * 36;
struct CatalogItem {
    QUrl url;
    QString label;
    qint64 bytes = -1;
    QByteArray sha256;
    qint64 offset = 0;
    qint64 packed = 0;
    qint64 sectionOffset = 0;
    QByteArray sectionHash = {};
    qint64 transferSize() const { return packed ? packed : bytes; }
    QUrl sectionUrl() const {
        QUrl result = url.adjusted(QUrl::RemoveQuery);
        result.setPath(result.path().chopped(4) + ".sections");
        return result;
    }
};
struct SectionPart {
    int tag;
    qint64 offset, size;
    QByteArray hash;
};
struct SectionUpdates {
    SectionPart map{-1, 0, 0, {}}, other{16, 0, 0, {}}, links{17, 0, 0, {}};
};
inline constexpr auto UpdateHeader = "WikiDictUpdates/1\n";
SectionUpdates sectionUpdates(const QByteArray &index, const QByteArray &sha256);
QList<SectionPart> parseSections(const CatalogItem &item, const QByteArray &header);
void unpackMember(const QString &path, QFile &output, qint64 size, const std::atomic_bool &cancelled);
struct PreparedImport {
    std::unique_ptr<QTemporaryDir> directory;
    Dictionary dictionary;
    QString stagedFile;
    QString editionGroup;
    std::optional<Dictionary> replacing;
    ~PreparedImport();
};
using Progress = std::function<void(const QString &, qint64, qint64)>;

// Restore an interrupted library mutation before opening its installed records.
void recoverPendingMutation(const QString &root);
QString sourceHost(const QString &root);
QString editionIdentity(const QString &root);
struct EmptyRelease {
    QString edition;
    QString date;
    qint64 inputPages = 0;
    QString summary() const;
};
// A completed empty publication is different from an unpopulated library folder.
std::optional<EmptyRelease> completedEmptyRelease(const QString &root);
bool isHttpsUrl(const QUrl &url);
QList<CatalogItem> parseCatalog(const QByteArray &data);
QList<Dictionary> installed(const QString &root);
QString dictionaryPath(const QString &root, const Dictionary &dictionary);
QString formatBytes(qint64 bytes);
bool containsDictionary(const QString &root, const Dictionary &dictionary);
std::shared_ptr<PreparedImport> prepareImport(const QString &root, const QString &source,
    const QByteArray &expectedHash, qint64 expectedBytes, const std::atomic_bool &cancel,
    const Progress &progress, const QString &sourceName = {});
void inspectSections(Dictionary &dictionary, const QString &directory, const std::atomic_bool &cancel, const Progress &progress);
std::shared_ptr<PreparedImport> prepareSections(const QString &root, const QString &directory,
    const QByteArray &catalogueHash, const std::atomic_bool &cancel,
    const Progress &progress, const QString &sourceName, const SectionSelection &selection,
    const std::optional<Dictionary> &existing);
void commitImport(const QString &root, PreparedImport &prepared);
void removeDictionary(const QString &root, const Dictionary &dictionary);
}
