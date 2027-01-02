#include <zlib.h>
#include <QScopeGuard>
#include "LibraryStore.hpp"
#include "DictApi.hpp"
#include "index.hpp"
#include "LibraryStoreRecovery_p.hpp"

#include <QBuffer>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDate>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLockFile>
#include <QLocale>
#include <QProcess>
#include <QRegularExpression>
#include <QSaveFile>
#include <QSet>
#include <QStandardPaths>
#include <QStorageInfo>
#include <QStringDecoder>
#include <QTemporaryDir>
#include <QtEndian>
#include <algorithm>
#include <stdexcept>

extern "C" bool wd_assemble(const char *folder);
extern "C" uint32_t wd_section_mask(const char *existing);
extern "C" bool wd_reselect(const char *folder, const char *existing, uint32_t oldMask, uint32_t newMask);

namespace LibraryStorage {
namespace {
[[noreturn]] void fail(const QString &message) { throw std::runtime_error(message.toStdString()); }
void checkCancel(const std::atomic_bool &cancel) {
    if (cancel.load()) fail(QStringLiteral("Cancelled"));
}
const QStringList kinds = {QStringLiteral("language"), QStringLiteral("thesaurus"),
    QStringLiteral("citations"), QStringLiteral("reconstruction"), QStringLiteral("rhymes"),
    QStringLiteral("sign_gloss"), QStringLiteral("supplemental"), QStringLiteral("alias")};

QString featureName(const QString &kind) {
    if (kind == QStringLiteral("sign_gloss")) return QStringLiteral("sign-gloss.wikblb");
    if (kind == QStringLiteral("alias")) return QStringLiteral("aliases.wikblb");
    if (!kinds.contains(kind) || kind == QStringLiteral("language")) fail(QStringLiteral("Unknown dictionary kind."));
    return kind + QStringLiteral(".wikblb");
}
void ensureRoot(const QString &root) {
    if (root.isEmpty() || !QDir().mkpath(root)) fail(QStringLiteral("Cannot create the dictionary folder."));
    if (QFileInfo::exists(QDir(root).filePath(QStringLiteral(".incomplete"))))
        fail(QStringLiteral("This dictionary folder contains an unfinished build. Choose another folder or finish the build first."));
    const QFileInfo languages(QDir(root).filePath(QStringLiteral("languages")));
    if (languages.isSymLink()) fail(QStringLiteral("The languages folder is a symbolic link. Choose a regular dictionary folder."));
}
QByteArray readFile(const QString &path, qint64 limit) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) fail(QStringLiteral("Cannot read %1: %2").arg(QFileInfo(path).fileName(), file.errorString()));
    if (file.size() > limit) fail(QStringLiteral("%1 is too large.").arg(QFileInfo(path).fileName()));
    const auto data = file.readAll();
    if (file.error() != QFileDevice::NoError) fail(file.errorString());
    return data;
}
QString editionGroup(const QString &name) {
    const auto match = QRegularExpression(QStringLiteral("^([a-z][a-z0-9_-]*wiktionary-[0-9]{8})-(?:[0-9a-f]{64}|aliases|supplemental|thesaurus|citations|reconstruction|rhymes|sign-gloss)\\.wikblb(?:\\.xz)?$")).match(QFileInfo(name).fileName());
    if (!match.hasMatch()) return {};
    const QString group = match.captured(1);
    const QString date = group.right(8);
    if (QDate::fromString(date, QStringLiteral("yyyyMMdd")).toString(QStringLiteral("yyyyMMdd")) != date)
        fail(QStringLiteral("The release filename contains an invalid snapshot date."));
    return group;
}
QString installedEditionGroup(const QString &root) {
    const QString path = QDir(root).filePath(QStringLiteral(".desktop-edition"));
    QByteArray bytes;
    if (QFileInfo::exists(path)) bytes = readFile(path, 256);
    else {
        const QString completePath = QDir(root).filePath(QStringLiteral("complete.json"));
        if (!QFileInfo::exists(completePath)) return {};
        const auto complete = QJsonDocument::fromJson(readFile(completePath, 4 * 1024 * 1024)).object();
        bytes = (complete.value(QStringLiteral("edition")).toString() + QChar('-') + complete.value(QStringLiteral("date")).toString()).toUtf8();
    }
    const QString group = QString::fromUtf8(bytes).trimmed();
    if (!bytes.isValidUtf8() || !QRegularExpression(QStringLiteral("^[a-z][a-z0-9_-]*wiktionary-[0-9]{8}$")).match(group).hasMatch() ||
        QDate::fromString(group.right(8), QStringLiteral("yyyyMMdd")).toString(QStringLiteral("yyyyMMdd")) != group.right(8))
        fail(QStringLiteral("This dictionary folder has an invalid edition marker."));
    return group;
}
// Canonical local publication members use content-kind names, while release
// downloads carry their edition in the asset name. Bind a local date only to
// the precise bytes listed for the validated member in the adjacent manifest.
QString localPublicationEdition(const QString &source, const Dictionary &dictionary, bool compressed,
                                const QByteArray &digest, qint64 bytes) {
    const QFileInfo member(source);
    if (member.isSymLink()) return {};
    QDir publication = member.absoluteDir();
    if (dictionary.kind == QStringLiteral("language")) {
        if (publication.dirName() != QStringLiteral("languages") || !publication.cdUp()) return {};
    }
    const QString expected = dictionaryPath(publication.absolutePath(), dictionary)
        + (compressed ? QStringLiteral(".xz") : QString());
    if (member.absoluteFilePath() != expected) return {};
    const QFileInfo manifest(publication.filePath(QStringLiteral("complete.json")));
    if (!manifest.isFile() || manifest.isSymLink() || manifest.size() > 4 * 1024 * 1024) return {};
    QFile metadataFile(manifest.filePath());
    if (!metadataFile.open(QIODevice::ReadOnly)) return {};
    const auto manifestBytes = metadataFile.read(4 * 1024 * 1024 + 1);
    if (!metadataFile.atEnd() || metadataFile.error() != QFileDevice::NoError || manifestBytes.size() > 4 * 1024 * 1024) return {};
    const auto complete = QJsonDocument::fromJson(manifestBytes).object();
    if (complete.value(QStringLiteral("status")) != QStringLiteral("built")) return {};
    const auto files = complete.value(QStringLiteral("publication_files")).toObject();
    const auto metadata = files.value(publication.relativeFilePath(expected)).toObject();
    if (metadata.isEmpty()) return {};
    if (metadata.value(QStringLiteral("size")).toInteger(-1) != bytes
        || metadata.value(QStringLiteral("sha256")).toString().toLatin1() != digest)
        return {};
    const auto identity = complete.value(QStringLiteral("edition")).toString() + QChar('-')
        + complete.value(QStringLiteral("date")).toString();
    const QString date = complete.value(QStringLiteral("date")).toString();
    if (date.size() != 8 || QDate::fromString(date, QStringLiteral("yyyyMMdd")).toString(QStringLiteral("yyyyMMdd")) != date) return {};
    static const QRegularExpression validIdentity(QStringLiteral("^[a-z][a-z0-9_-]*wiktionary-[0-9]{8}$"));
    return validIdentity.match(identity).hasMatch() ? identity : QString();
}
void checkEditionGroup(const QString &root, const QString &incoming) {
    const QString current = installedEditionGroup(root);
    if (!current.isEmpty() && current != incoming)
        fail(QStringLiteral("This folder belongs to %1. Choose a separate folder for another edition or unlabelled files.").arg(current));
    if (current.isEmpty() && !incoming.isEmpty()) {
        for (const QString &directory : {root, QDir(root).filePath(QStringLiteral("languages"))})
            if (!QDir(directory).entryList({QStringLiteral("*.wikblb"), QStringLiteral("*.wikblb.xz")}, QDir::Files).isEmpty())
                fail(QStringLiteral("The existing files have no edition identity. Import this release into an empty folder."));
    }
}
QStringList headings(const QString &root) {
    const QString path = QDir(root).filePath(QStringLiteral("languages.tsv"));
    if (!QFileInfo::exists(path)) return {};
    const QByteArray bytes = readFile(path, 16 * 1024 * 1024);
    if (!bytes.isValidUtf8()) fail(QStringLiteral("The language list is not valid UTF-8."));
    QStringList lines = QString::fromUtf8(bytes).split(QLatin1Char('\n'));
    if (!lines.isEmpty() && lines.last().isEmpty()) lines.removeLast();
    if (lines.isEmpty() || lines.takeFirst() != QStringLiteral("heading"))
        fail(QStringLiteral("This folder has an invalid languages.tsv file."));
    QSet<QString> seen;
    for (const QString &line : lines) {
        if (line.isEmpty() || seen.contains(line)) fail(QStringLiteral("The language list contains an empty or duplicate heading."));
        seen.insert(line);
    }
    return lines;
}
QByteArray manifest(const QStringList &entries) {
    return QStringLiteral("heading\n").toUtf8() + (entries.isEmpty() ? QByteArray() : entries.join(QLatin1Char('\n')).toUtf8() + '\n');
}
constexpr int MetadataLimit = 32 * 1024 * 1024;
constexpr int JournalLimit = 68 * 1024 * 1024; // base64 metadata plus the language list and journal
QJsonObject metadata(const QString &root) {
    QFile file(QDir(root).filePath(QStringLiteral(".desktop-library.json")));
    if (!file.open(QIODevice::ReadOnly) || file.size() > MetadataLimit) return {};
    return QJsonDocument::fromJson(file.readAll()).object();
}
void saveMetadata(const QString &root, QJsonObject object) {
    QSaveFile file(QDir(root).filePath(QStringLiteral(".desktop-library.json")));
    const QByteArray bytes = QJsonDocument(object).toJson(QJsonDocument::Compact);
    if (bytes.size() > MetadataLimit || !file.open(QIODevice::WriteOnly) ||
        file.write(bytes) != bytes.size() || !file.commit()) fail(QStringLiteral("Cannot save installed dictionary details."));
}
void clearDerivedIndex(const QString &path) {
    const QDir folder(QFileInfo(path).absolutePath());
    const QFileInfo cache(folder.filePath(QStringLiteral(".dict-cache")));
    if (!cache.isDir() || cache.isSymLink()) return;
    QFile::remove(QDir(cache.filePath()).filePath(QFileInfo(path).fileName() + QStringLiteral(".idx")));
}
QByteArray nulField(QFile &file) {
    QByteArray result;
    char ch = 0;
    while (file.getChar(&ch)) {
        if (ch == '\0') {
            if (!result.isValidUtf8()) fail(QStringLiteral("The dictionary contains invalid UTF-8 text."));
            return result;
        }
        if (result.size() >= 1024 * 1024) fail(QStringLiteral("The dictionary contains an oversized text field."));
        result.append(ch);
    }
    fail(QStringLiteral("The dictionary is truncated."));
}
quint64 varuint(QIODevice &file) {
    quint64 value = 0;
    for (int shift = 0; shift < 64; shift += 7) {
        char ch;
        if (!file.getChar(&ch)) fail(QStringLiteral("The dictionary is truncated."));
        const auto byte = static_cast<unsigned char>(ch);
        if (shift == 63 && byte > 1) fail(QStringLiteral("The dictionary contains an invalid record length."));
        value |= quint64(byte & 127) << shift;
        if (!(byte & 128)) {
            if (shift != 0 && byte == 0) fail(QStringLiteral("The dictionary contains an invalid record length."));
            return value;
        }
    }
    fail(QStringLiteral("The dictionary contains an invalid record length."));
}
QByteArray validateAlias(const QByteArray &payload, const QByteArray &key) {
    const auto invalid = [] { fail(QStringLiteral("The dictionary contains an invalid redirect record.")); };
    if (payload.size() < 15 || !payload.startsWith("DAL1")) invalid();
    const auto sourceNamespace = qFromLittleEndian<quint32>(payload.constData() + 4);
    const auto sourceKind = static_cast<unsigned char>(payload[8]);
    const auto hasNamespace = static_cast<unsigned char>(payload[9]);
    const auto targetNamespace = qFromLittleEndian<quint32>(payload.constData() + 10);
    const auto targetKind = static_cast<unsigned char>(payload[14]);
    if (sourceKind < 1 || sourceKind > 7 || hasNamespace > 1 || targetKind > 7 ||
        (sourceKind == 1) != (sourceNamespace == 0) || (!hasNamespace && targetNamespace != 0) ||
        (targetKind && (!hasNamespace || (targetKind == 1) != (targetNamespace == 0)))) invalid();
    QBuffer input;
    input.setData(payload);
    input.open(QIODevice::ReadOnly);
    input.seek(15);
    QList<QByteArray> fields;
    for (int i = 0; i < 7; ++i) {
        const quint64 length = varuint(input);
        if (length > quint64(input.bytesAvailable())) invalid();
        fields.append(input.read(qint64(length)));
        if (i < 6 && (!fields.last().isValidUtf8() || fields.last().contains('\0') || (i < 4 && fields.last().isEmpty()))) invalid();
    }
    // Presentation versions and bodies are checked by the native record decoder below.
    if (!input.atEnd() || fields[5].size() > 255) invalid();
    const auto lookupKey = [&](const QByteArray &title, unsigned char kind) {
        if (kind == 1 || kind == 7) return title;
        const qsizetype colon = title.indexOf(':');
        if (colon < 0) invalid();
        return title.mid(colon + 1);
    };
    if (fields[1] != lookupKey(fields[0], sourceKind) ||
        (targetKind ? fields[4].isEmpty() || fields[4] != lookupKey(fields[3], targetKind) : !fields[4].isEmpty()) ||
        key != QByteArray(1, char('0' + sourceKind)) + '\t' + fields[1]) invalid();
    return fields[6];
}
Dictionary validate(const QString &path, const std::atomic_bool &cancel, const Progress &progress, bool verified) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) fail(file.errorString());
    const auto version = file.read(8);
    const bool indexed = version == "WIKBLB09";
    if (!indexed && version != QByteArrayLiteral("WIKBLB08")) fail(QStringLiteral("This file is not a WikiDict dictionary. Choose a .wikblb or .wikblb.xz file."));
    char ch;
    if (!file.getChar(&ch)) fail(QStringLiteral("The dictionary has an invalid kind."));
    const auto kindTag = static_cast<unsigned char>(ch);
    if (kindTag < 1 || kindTag > kinds.size() || (indexed && kindTag != 1)) fail(QStringLiteral("The dictionary has an invalid kind."));
    Dictionary result;
    result.kind = kinds.at(kindTag - 1);
    if (kindTag == 1) {
        nulField(file); // The reader obtains the language code from the dictionary itself.
        result.heading = QStringDecoder(QStringDecoder::Utf8, QStringConverter::Flag::ConvertInitialBom)(nulField(file));
        if (result.heading.isEmpty() || result.heading.contains(QLatin1Char('\n')))
            fail(QStringLiteral("The dictionary has an invalid language heading."));
    } else {
        result.heading = result.kind;
        result.heading.replace(QLatin1Char('_'), QLatin1Char(' '));
        result.heading[0] = result.heading[0].toUpper();
    }
    // This handle and its error buffer live entirely in the import worker.
    const qint64 headerEnd = file.pos();
    if (!file.seek(0)) fail(file.errorString());
    const QByteArray header = file.read(headerEnd);
    if (header.size() != headerEnd) fail(file.errorString());
    DictApi validator(QFileInfo(path).absolutePath());
    if (indexed) {
        const auto *mapped = file.map(0, file.size());
        if (!mapped) fail(file.errorString());
        const wikiblob::Index index({reinterpret_cast<const char *>(mapped), size_t(file.size())}, headerEnd);
        auto bytes = [](std::string_view s) { return QByteArray::fromRawData(s.data(), qsizetype(s.size())); };
        std::string block;
        result.words = index.size();
        for (size_t i = 0; i < index.size(); ++i) {
            if (i % 2048 == 0) {
                checkCancel(cancel);
                progress(QStringLiteral("Checking index"), i, result.words);
            }
            index.verifyRow(i);
            const auto title = bytes(index.title(i));
            if (!title.isValidUtf8()) fail(QStringLiteral("Invalid dictionary title"));
            // Release members are verified by their SHA-256. Local files also
            // need semantic validation, one independently compressed block at a time.
            if (!verified) {
                if (index.first(i)) index.unpack(i,block);
                validator.validateRecord(header, title, bytes(index.record(i,block)));
            }
        }
        return result;
    }
    QByteArray previous;
    result.words = 0;
    qint64 lastProgress = 0;
    while (file.pos() < file.size()) {
        checkCancel(cancel);
        const QByteArray title = nulField(file);
        if (title.isEmpty() || (!previous.isEmpty() && previous.compare(title) >= 0))
            fail(QStringLiteral("Dictionary titles must be nonempty, unique and sorted."));
        previous = title;
        const quint64 length = varuint(file);
        if (length < 4 || length > 64 * 1024 * 1024 || length > quint64(file.size() - file.pos()))
            fail(QStringLiteral("The dictionary contains an invalid or truncated record."));
        const QByteArray payload = file.read(qint64(length));
        if (quint64(payload.size()) != length) fail(QStringLiteral("The dictionary contains an invalid or truncated record."));
        if (result.kind == QStringLiteral("alias")) validateAlias(payload, title);
        validator.validateRecord(header, title, payload);
        checkCancel(cancel);
        ++result.words;
        if (file.pos() - lastProgress > 1024 * 1024) {
            lastProgress = file.pos();
            progress(QStringLiteral("Checking dictionary"), file.pos(), file.size());
        }
    }
    if (result.words == 0 && result.kind == QStringLiteral("language")) fail(QStringLiteral("This dictionary has no entries."));
    return result;
}
qint64 availableBytes(const QString &root) {
    const QStorageInfo storage(root);
    return storage.isValid() && storage.bytesAvailable() >= 0
        ? std::min(MaxDownloadBytes, storage.bytesAvailable() - SpaceReserve) : MaxDownloadBytes;
}
void decompress(const QString &source, const QString &destination, const QString &root,
                const std::atomic_bool &cancel, const Progress &progress) {
    const QString executable = QStandardPaths::findExecutable(QStringLiteral("xz"));
    if (executable.isEmpty()) fail(QStringLiteral("Compressed import needs xz. Install xz or choose an uncompressed .wikblb file."));
    QFile output(destination);
    if (!output.open(QIODevice::WriteOnly)) fail(output.errorString());
    QProcess process;
    process.setProgram(executable);
    process.setArguments({QStringLiteral("--decompress"), QStringLiteral("--stdout"), QStringLiteral("--"), source});
    process.start(QIODevice::ReadOnly);
    if (!process.waitForStarted(5000)) fail(QStringLiteral("Could not start xz: %1").arg(process.errorString()));
    qint64 size = 0;
    const qint64 maximum = availableBytes(root);
    try {
        do {
            checkCancel(cancel);
            process.waitForReadyRead(50);
            const QByteArray bytes = process.readAllStandardOutput();
            size += bytes.size();
            if (size > maximum) fail(QStringLiteral("There is not enough free space to unpack this dictionary."));
            if (output.write(bytes) != bytes.size()) fail(output.errorString());
            process.readAllStandardError();
            progress(QStringLiteral("Unpacking dictionary"), size, -1);
        } while (process.state() != QProcess::NotRunning);
        if (process.exitStatus() != QProcess::NormalExit || process.exitCode() != 0)
            fail(QStringLiteral("The compressed dictionary is damaged or incomplete."));
    } catch (...) {
        process.kill();
        process.waitForFinished(5000);
        throw;
    }
}
}

namespace {
QString mutationJournal(const QString &root) {
    return QDir(root).filePath(QStringLiteral(".desktop-mutation.json"));
}
QByteArray payloadHash(const QString &path) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) fail(QStringLiteral("Cannot read the installed dictionary for recovery."));
    QCryptographicHash hash(QCryptographicHash::Sha256);
    if (!hash.addData(&file)) fail(QStringLiteral("Cannot read the installed dictionary for recovery."));
    return hash.result().toHex();
}
void atomicBytes(const QString &path, const QByteArray &bytes) {
    QSaveFile file(path);
    if (!file.open(QIODevice::WriteOnly) || file.write(bytes) != bytes.size() || !file.commit())
        fail(QStringLiteral("Cannot save dictionary recovery metadata."));
}
// Called only with .library.lock held. Repeating this after another interruption
// restores the same prior state; a backup is never discarded before restoration.
void recoverMutationLocked(const QString &root) {
    try {
    const QString journalPath = mutationJournal(root);
    if (!QFileInfo::exists(journalPath)) return;
    const auto document = QJsonDocument::fromJson(readFile(journalPath, JournalLimit));
    const auto journal = document.object();
    const QString directory = journal.value(QStringLiteral("directory")).toString();
    const QFileInfo folder(directory);
    if (journal.value(QStringLiteral("version")).toInt() != 1 || folder.absolutePath() != QDir(root).absolutePath()
        || !(folder.fileName().startsWith(QStringLiteral(".import-")) || folder.fileName().startsWith(QStringLiteral(".remove-"))))
        fail(QStringLiteral("Dictionary recovery metadata is incomplete. Recovery files have been retained."));
    const QString state = journal.value(QStringLiteral("state")).toString();
    if (state != QStringLiteral("pending") && state != QStringLiteral("committed"))
        fail(QStringLiteral("Dictionary recovery state is incomplete. Recovery files have been retained."));
    if (state == QStringLiteral("committed")) {
        if (QDir(directory).exists() && !QDir(directory).removeRecursively())
            fail(QStringLiteral("Cannot retire completed dictionary staging. Recovery metadata has been retained."));
        if (!QFile::remove(journalPath)) fail(QStringLiteral("Cannot finish dictionary cleanup."));
        return;
    }
    QString failure;
    auto attempt = [&](const auto &restore) {
        try { restore(); }
        catch (const std::exception &error) {
            if (failure.isEmpty()) failure = QString::fromUtf8(error.what());
        }
    };
    for (const auto &value : journal.value(QStringLiteral("payloads")).toArray()) {
        attempt([&] {
        const auto item = value.toObject();
        const QString path = QDir(root).filePath(item.value(QStringLiteral("path")).toString());
        const QString backup = QDir(directory).filePath(item.value(QStringLiteral("backup")).toString());
        if (QFileInfo::exists(backup)) {
            if (payloadHash(backup) != item.value(QStringLiteral("sha256")).toString().toLatin1())
                fail(QStringLiteral("Dictionary recovery copy has changed. Recovery files have been retained."));
            if ((QFileInfo::exists(path) && !QFile::remove(path)) || !QFile::rename(backup, path))
                fail(QStringLiteral("Cannot restore the installed dictionary. Recovery files have been retained."));
        } else if (item.value(QStringLiteral("existed")).toBool()) {
            if (!QFileInfo::exists(path) || payloadHash(path) != item.value(QStringLiteral("sha256")).toString().toLatin1())
                fail(QStringLiteral("Dictionary recovery is incomplete. Recovery files have been retained."));
        } else if (QFileInfo::exists(path) && !QFile::remove(path)) {
            fail(QStringLiteral("Cannot restore the dictionary folder. Recovery files have been retained."));
        }
        });
    }
    for (const auto &value : journal.value(QStringLiteral("metadata")).toArray()) {
        attempt([&] {
        const auto item = value.toObject();
        const QString path = QDir(root).filePath(item.value(QStringLiteral("path")).toString());
        if (item.value(QStringLiteral("existed")).toBool())
            atomicBytes(path, QByteArray::fromBase64(item.value(QStringLiteral("bytes")).toString().toLatin1()));
        else if (QFileInfo::exists(path) && !QFile::remove(path))
            fail(QStringLiteral("Cannot restore dictionary metadata. Recovery files have been retained."));
        });
    }
    if (!failure.isEmpty()) fail(failure);
    if (QDir(directory).exists() && !QDir(directory).removeRecursively())
        fail(QStringLiteral("Cannot retire dictionary recovery staging. Recovery metadata has been retained."));
    if (!QFile::remove(journalPath)) fail(QStringLiteral("Cannot finish dictionary recovery."));
    } catch (const std::exception &error) {
        throw UnrestoredMutation(error.what());
    }
}
void finishMutationLocked(const QString &root) {
    const QString path = mutationJournal(root);
    auto journal = QJsonDocument::fromJson(readFile(path, JournalLimit)).object();
    journal.insert(QStringLiteral("state"), QStringLiteral("committed"));
    atomicBytes(path, QJsonDocument(journal).toJson());
    recoverMutationLocked(root);
}
}
void detail::beginMutation(const QString &root, QTemporaryDir &directory, const QStringList &paths, const Dictionary *replacing) {
    QJsonArray payloads, metadata;
    for (qsizetype i = 0; i < paths.size(); ++i) {
        const bool existed = QFileInfo::exists(paths[i]);
        if (QFileInfo(paths[i]).isSymLink()) fail(QStringLiteral("Cannot change a dictionary that is a symbolic link."));
        const auto hash = existed ? payloadHash(paths[i]) : QByteArray();
        if (replacing && (paths[i] == replacing->path ? hash != replacing->sha256 : existed))
            fail(QStringLiteral("The installed dictionary changed. Reopen the library and try again."));
        payloads.append(QJsonObject{{QStringLiteral("path"), QDir(root).relativeFilePath(paths[i])},
            {QStringLiteral("backup"), QStringLiteral("previous-%1").arg(i)},
            {QStringLiteral("existed"), existed},
            {QStringLiteral("sha256"), QString::fromLatin1(hash)}});
    }
    for (const auto &name : {QStringLiteral("languages.tsv"), QStringLiteral(".desktop-edition"), QStringLiteral(".desktop-library.json")}) {
        const QString path = QDir(root).filePath(name);
        const bool existed = QFileInfo::exists(path);
        const int limit = name == ".desktop-library.json" ? MetadataLimit : name == "languages.tsv" ? 16 * 1024 * 1024 : 256;
        metadata.append(QJsonObject{{QStringLiteral("path"), name}, {QStringLiteral("existed"), existed},
            {QStringLiteral("bytes"), existed ? QString::fromLatin1(readFile(path, limit).toBase64()) : QString()}});
    }
    if (QFileInfo::exists(mutationJournal(root))) fail(QStringLiteral("A dictionary operation needs recovery first."));
    atomicBytes(mutationJournal(root), QJsonDocument(QJsonObject{{QStringLiteral("version"), 1},
        {QStringLiteral("state"), QStringLiteral("pending")},
        {QStringLiteral("directory"), directory.path()}, {QStringLiteral("payloads"), payloads},
        {QStringLiteral("metadata"), metadata}}).toJson());
    directory.setAutoRemove(false); // Survives caught errors and ordinary process termination.
}
void recoverPendingMutation(const QString &root) {
    if (root.isEmpty() || !QFileInfo::exists(mutationJournal(root))) return;
    QLockFile lock(QDir(root).filePath(QStringLiteral(".library.lock")));
    if (!lock.tryLock()) fail(QStringLiteral("Another dictionary operation is using this folder. Try again when it finishes."));
    recoverMutationLocked(root);
}

PreparedImport::~PreparedImport() = default;
bool isHttpsUrl(const QUrl &url) {
    return url.isValid() && url.scheme() == QStringLiteral("https") && !url.host().isEmpty()
        && url.userInfo().isEmpty() && !url.hasFragment();
}
void unpackMember(const QString &path, QFile &output, qint64 size, const std::atomic_bool &cancelled) {
    QFile input(path);
    z_stream z{};
    if (!input.open(QIODevice::ReadOnly) || inflateInit2(&z, -MAX_WBITS) != Z_OK)
        fail(QStringLiteral("Cannot open dictionary download"));
    const auto cleanup = qScopeGuard([&] { inflateEnd(&z); });
    unsigned char in[65536], out[65536];
    int status = Z_OK;
    while (status == Z_OK) {
        if (cancelled.load()) fail(QStringLiteral("Cancelled"));
        if (!z.avail_in) {
            auto n = input.read(reinterpret_cast<char *>(in), sizeof(in));
            if (n < 0) fail(input.errorString());
            z.next_in = in;
            z.avail_in = n;
        }
        z.next_out = out;
        z.avail_out = sizeof(out);
        status = inflate(&z, Z_NO_FLUSH);
        const qint64 count = sizeof(out) - z.avail_out;
        if (qint64(z.total_out) > size || output.write(reinterpret_cast<char *>(out), count) != count)
            fail(QStringLiteral("Invalid size or insufficient space"));
    }
    if (status != Z_STREAM_END || qint64(z.total_out) != size || qint64(z.total_in) != input.size() || !output.flush())
        fail(QStringLiteral("Incomplete dictionary"));
}
static QByteArray unpackCatalog(const QByteArray &data) {
    QByteArray rows(16 * 1024 * 1024, Qt::Uninitialized);
    uLongf size = rows.size();
    const auto payload = data.sliced(qstrlen(UpdateHeader));
    if (uncompress(reinterpret_cast<Bytef *>(rows.data()), &size,
                   reinterpret_cast<const Bytef *>(payload.constData()), payload.size()) != Z_OK)
        return {};
    rows.resize(size);
    return rows;
}

SectionUpdates sectionUpdates(const QByteArray &index, const QByteArray &sha256) {
    // Keep the small catalogue as bytes. Decode just the selected pair.
    if (sha256.size() != 64 || !index.startsWith(UpdateHeader) || index.size() > CatalogLimit) return {};
    const auto rows = '\n' + unpackCatalog(index);
    const auto start = rows.indexOf('\n' + sha256 + '\t');
    if (start < 0) return {};
    const auto end = rows.indexOf('\n', start + 1);
    const auto row = rows.mid(start + 1, end < 0 ? -1 : end - start - 1).trimmed().split('\t');
    if (row.size() != 14) return {};
    bool ok;
    auto offset = row.at(1).toLongLong(&ok);
    if (!ok || offset < 0) return {};
    SectionUpdates result;
    int i = 2;
    for (auto *part : {&result.map, &result.other, &result.links}) {
        part->offset = offset;
        part->size = row.at(i++).toLongLong(&ok);
        if (!ok || part->size < 0 || part->size > MaxDownloadBytes - offset) return {};
        const auto &hex = row.at(i++);
        part->hash = QByteArray::fromHex(hex);
        if (hex.size() != 64 || part->hash.size() != 32) return {};
        offset += part->size;
    }
    return result;
}

QList<SectionPart> parseSections(const CatalogItem &item, const QByteArray &header) {
    if (header.size() != SectionHeaderBytes ||
        QCryptographicHash::hash(header, QCryptographicHash::Sha256).toHex() != item.sectionHash)
        fail(QStringLiteral("Invalid section index"));
    qint64 offset = item.sectionOffset + SectionHeaderBytes;
    QList<SectionPart> parts;
    for (int i = 0; i < SectionHeaderBytes / 36; ++i) {
        const qint64 size = qFromLittleEndian<quint32>(header.constData() + i * 36);
        if ((!i && !size) || offset > MaxDownloadBytes - size) fail(QStringLiteral("Invalid section size"));
        if (size) parts.append({i ? i + 2 : 0, offset, size, header.mid(i * 36 + 4, 32)});
        offset += size;
    }
    return parts;
}

static QString sectionSource(const Dictionary &dictionary, const QString &directory) {
    return dictionary.path.endsWith(".xz") ? QDir(directory).filePath("existing") : dictionary.path;
}

void inspectSections(Dictionary &dictionary, const QString &directory, const std::atomic_bool &cancel, const Progress &progress) {
    const auto source = sectionSource(dictionary, directory);
    if (dictionary.sha256.isEmpty()) dictionary.sha256 = payloadHash(dictionary.path);
    if (source != dictionary.path) decompress(dictionary.path, source, directory, cancel, progress);
    if (dictionary.catalogueHash.isEmpty())
        dictionary.catalogueHash = source == dictionary.path ? dictionary.sha256 : payloadHash(source);
    if (dictionary.sections.mask < 0) {
        const auto mask = wd_section_mask(QFile::encodeName(source).constData());
        if (mask & ~0x1fff8u) fail(QStringLiteral("This dictionary does not support section changes."));
        dictionary.sections.mask = int(mask);
    }
    checkCancel(cancel);
}

std::shared_ptr<PreparedImport> prepareSections(const QString &root, const QString &directory,
        const QByteArray &catalogueHash, const std::atomic_bool &cancel,
        const Progress &progress, const QString &sourceName, const SectionSelection &selection,
        const std::optional<Dictionary> &existing) {
    checkCancel(cancel);
    const auto folder = QFile::encodeName(directory);
    const auto path = QDir(directory).filePath("out.wikblb");
    std::shared_ptr<PreparedImport> prepared;
    if (existing) {
        const auto &old = *existing;
        const auto source = QFile::encodeName(sectionSource(old, directory));
        if (!wd_reselect(folder.constData(), source.constData(), old.sections.mask, selection.mask))
            fail(QStringLiteral("Cannot update dictionary sections"));
        checkCancel(cancel);
        prepared = std::make_shared<PreparedImport>();
        prepared->directory = std::make_unique<QTemporaryDir>(QDir(root).filePath(".import-XXXXXX"));
        if (!prepared->directory->isValid()) fail(QStringLiteral("Cannot stage the updated dictionary."));
        auto &updated = prepared->dictionary;
        updated = validate(path, cancel, progress, true);
        updated.definitionLanguage = old.definitionLanguage;
        if (!old.definitionLanguage.isEmpty()) updated.heading += QStringLiteral(" → ") + old.definitionLanguage;
        updated.path = dictionaryPath(root, updated);
        if (updated.heading != old.heading || updated.kind != old.kind || (old.words >= 0 && old.words != updated.words)
            || (updated.path != old.path && updated.path + ".xz" != old.path))
            fail(QStringLiteral("The updated dictionary does not match the installed copy."));
        updated.bytes = QFileInfo(path).size();
        updated.sha256 = payloadHash(path);
        prepared->editionGroup = installedEditionGroup(root);
        prepared->replacing = old;
        prepared->stagedFile = path;
    } else {
        if (!wd_assemble(folder.constData())) fail(QStringLiteral("Cannot assemble dictionary sections"));
        checkCancel(cancel);
        prepared = prepareImport(root, path, payloadHash(path), QFileInfo(path).size(), cancel, progress, sourceName);
    }
    prepared->dictionary.catalogueHash = catalogueHash;
    prepared->dictionary.sections = selection;
    return prepared;
}

QList<CatalogItem> parseCatalog(const QByteArray &input) {
    const bool combined = input.startsWith(UpdateHeader);
    if (input.size() > CatalogLimit) fail(QStringLiteral("Catalogue too large"));
    const auto data = combined ? unpackCatalog(input) : input;
    if ((combined && data.isEmpty()) || !data.isValidUtf8())
        fail(QStringLiteral("The catalogue is too large or is not valid UTF-8."));
    QList<CatalogItem> result;
    QSet<QUrl> seen;
    const auto lines = QString::fromUtf8(data).split(QLatin1Char('\n'));
    const bool selective = combined || data.startsWith("WikiDict/3\n");
    const bool indexed = selective || data.startsWith("WikiDict/2\n");
    const bool release = indexed || data.startsWith("WikiDict/1\n");
    static const QRegularExpression archive(QStringLiteral("^[a-z_]+wiktionary-[0-9]{8}[.](?:zip|wdb)$"));
    static const QRegularExpression checksum(QStringLiteral("^[a-f0-9]{64}$"));
    for (const auto &raw : lines) {
        const QString line = raw.trimmed();
        if (release && !combined && line == lines.first()) continue;
        if (line.isEmpty() || line.startsWith(QLatin1Char('#'))) continue;
        auto fields = line.split(QLatin1Char('\t'));
        if (combined) {
            if (fields.size() != 14) fail(QStringLiteral("Invalid catalogue row"));
            fields = QStringList{fields[8], fields[9], fields[10], fields[10], fields[0], fields[11], fields[12], fields[13]};
        }
        if (release) {
            if (fields.size() != (selective ? 8 : 6) || !archive.match(fields[0]).hasMatch() || !checksum.match(fields[4]).hasMatch()
                    || indexed != fields[0].endsWith(".wdb") || result.size() >= 50000)
                fail(QStringLiteral("Invalid release catalogue"));
            bool valid = false;
            const auto offset = fields[1].toLongLong(&valid);
            const auto packed = fields[2].toLongLong(), size = fields[3].toLongLong();
            if (!valid || offset < 0 || packed <= 0 || offset > MaxDownloadBytes - packed ||
                size <= 0 || size > MaxDownloadBytes || (indexed && size != packed))
                fail(QStringLiteral("Invalid release range"));
            QUrl url(Release + fields[0]);
            url.setQuery("member=" + QString::number(offset));
            CatalogItem item{url, fields[5], size, fields[4].toLatin1(), offset, packed};
            if (selective) {
                item.sectionOffset = fields[6].toLongLong(&valid);
                if (!valid || item.sectionOffset < 0 || item.sectionOffset > MaxDownloadBytes - SectionHeaderBytes ||
                    !checksum.match(fields[7]).hasMatch()) fail(QStringLiteral("Invalid section index"));
                item.sectionHash = fields[7].toLatin1();
            }
            result.append(std::move(item));
            continue;
        }
        if (fields.size() > 4) fail(QStringLiteral("The catalogue contains an invalid row."));
        CatalogItem item;
        item.url = QUrl(fields[0], QUrl::StrictMode);
        if (!isHttpsUrl(item.url)) fail(QStringLiteral("Catalogue links must use HTTPS without credentials or fragments."));
        if (seen.contains(item.url)) fail(QStringLiteral("The catalogue contains duplicate dictionary links."));
        seen.insert(item.url);
        item.label = fields.size() > 1 ? fields[1] : QString();
        if (item.label.isEmpty()) {
            item.label = QFileInfo(item.url.path()).fileName();
            if (item.label.endsWith(QStringLiteral(".wikblb.xz"))) item.label.chop(10);
            else if (item.label.endsWith(QStringLiteral(".wikblb"))) item.label.chop(7);
            if (item.label.isEmpty()) item.label = item.url.host();
        }
        if (fields.size() > 2 && !fields[2].isEmpty()) {
            bool ok = false;
            item.bytes = fields[2].toLongLong(&ok);
            if (!ok || item.bytes <= 0 || item.bytes > MaxDownloadBytes) fail(QStringLiteral("The catalogue contains an invalid dictionary size."));
        }
        if (fields.size() > 3 && !fields[3].isEmpty()) {
            const QString hash = fields[3].toLower();
            if (!QRegularExpression(QStringLiteral("^[0-9a-f]{64}$")).match(hash).hasMatch())
                fail(QStringLiteral("The catalogue contains an invalid SHA-256 checksum."));
            item.sha256 = hash.toLatin1();
        }
        result.append(item);
        if (result.size() > 10000) fail(QStringLiteral("The catalogue contains too many dictionaries."));
    }
    return result;
}
QString editionIdentity(const QString &root) {
    return installedEditionGroup(root);
}
QString EmptyRelease::summary() const {
    return QStringLiteral("Completed %1 release (%2): %3 source pages processed, no published dictionaries.")
        .arg(edition, QDate::fromString(date, QStringLiteral("yyyyMMdd")).toString(Qt::ISODate),
            QLocale().toString(inputPages));
}
std::optional<EmptyRelease> completedEmptyRelease(const QString &root) {
    const QDir directory(root);
    const QFileInfo completeFile(directory.filePath(QStringLiteral("complete.json")));
    if (!completeFile.exists() && !completeFile.isSymLink()) return std::nullopt;
    if (!directory.exists() || !directory.isReadable() || !completeFile.isFile() || completeFile.isSymLink())
        fail(QStringLiteral("Cannot read the completed release metadata."));
    QJsonParseError parseError;
    const auto document = QJsonDocument::fromJson(readFile(completeFile.filePath(), 4 * 1024 * 1024), &parseError);
    if (parseError.error != QJsonParseError::NoError || !document.isObject())
        fail(QStringLiteral("The completed release metadata is invalid."));
    const auto complete = document.object();
    if (complete.value(QStringLiteral("status")).toString() != QStringLiteral("empty")) return std::nullopt;
    EmptyRelease release{complete.value(QStringLiteral("edition")).toString(),
        complete.value(QStringLiteral("date")).toString(),
        complete.value(QStringLiteral("input_pages")).toInteger(-1)};
    const auto pages = complete.value(QStringLiteral("input_pages"));
    const auto blobs = complete.value(QStringLiteral("blobs"));
    if (!QRegularExpression(QStringLiteral("^[a-z][a-z0-9_-]*wiktionary$")).match(release.edition).hasMatch()
        || QDate::fromString(release.date, QStringLiteral("yyyyMMdd")).toString(QStringLiteral("yyyyMMdd")) != release.date
        || release.date.size() != 8 || !pages.isDouble() || release.inputPages < 0
        || pages.toDouble() != double(release.inputPages) || !blobs.isDouble() || blobs.toDouble() != 0
        || installedEditionGroup(root) != release.edition + QChar('-') + release.date)
        fail(QStringLiteral("The completed empty release metadata is inconsistent."));
    const QFileInfo incomplete(directory.filePath(QStringLiteral(".incomplete")));
    const QFileInfo index(directory.filePath(QStringLiteral("languages.tsv")));
    const QFileInfo languages(directory.filePath(QStringLiteral("languages")));
    const QDir languageDirectory(languages.filePath());
    const QStringList blobNames{QStringLiteral("*.wikblb"), QStringLiteral("*.wikblb.xz")};
    const auto entries = QDir::AllEntries | QDir::Hidden | QDir::System | QDir::NoDotAndDotDot;
    if (incomplete.exists() || incomplete.isSymLink() || !index.isFile() || index.isSymLink()
        || readFile(index.filePath(), 16) != QByteArrayLiteral("heading\n")
        || !directory.entryList(blobNames, entries).isEmpty() || languages.isSymLink()
        || (languages.exists() && (!languages.isDir() || !languageDirectory.isReadable()
            || !languageDirectory.entryList(blobNames, entries).isEmpty())))
        fail(QStringLiteral("The completed empty release does not match this dictionary folder."));
    return release;
}
QString sourceHost(const QString &root) {
    QString group = installedEditionGroup(root);
    if (group.isEmpty()) return {};
    group.chop(9); // The separator and snapshot date.
    group.chop(10); // The Wikimedia database suffix "wiktionary".
    return group.replace(QChar('_'), QChar('-')) + QStringLiteral(".wiktionary.org");
}
QString dictionaryPath(const QString &root, const Dictionary &dictionary) {
    if (dictionary.kind != QStringLiteral("language")) return QDir(root).filePath(featureName(dictionary.kind));
    const QByteArray hash = QCryptographicHash::hash(dictionary.heading.toUtf8(), QCryptographicHash::Sha256).toHex();
    const auto suffix = dictionary.definitionLanguage.isEmpty() ? QString() : "." + dictionary.definitionLanguage;
    return QDir(root).filePath(QStringLiteral("languages/") + QString::fromLatin1(hash) + suffix + QStringLiteral(".wikblb"));
}
QString formatBytes(qint64 bytes) {
    if (bytes < 0) return QStringLiteral("Size unknown");
    if (bytes < 1024) return QStringLiteral("%1 B").arg(bytes);
    if (bytes < 1024 * 1024) return QStringLiteral("%1 KiB").arg(bytes / 1024.0, 0, 'f', 1);
    if (bytes < 1024LL * 1024 * 1024) return QStringLiteral("%1 MiB").arg(bytes / (1024.0 * 1024), 0, 'f', 1);
    return QStringLiteral("%1 GiB").arg(bytes / (1024.0 * 1024 * 1024), 0, 'f', 2);
}
QList<Dictionary> installed(const QString &root) {
    recoverPendingMutation(root);
    QList<Dictionary> result;
    if (root.isEmpty() || !QDir(root).exists()) return result;
    const auto cache = metadata(root);
    auto append = [&](Dictionary dictionary) {
        QString raw = dictionaryPath(root, dictionary);
        if (dictionary.kind == "language" && !QFileInfo::exists(raw) && !QFileInfo::exists(raw + ".xz")) {
            static const QRegularExpression qualified(QStringLiteral(" → ([a-z_]+)$"));
            dictionary.definitionLanguage = qualified.match(dictionary.heading).captured(1);
            if (dictionary.definitionLanguage.isEmpty()) return;
            raw = dictionaryPath(root, dictionary);
        }
        dictionary.path = QFileInfo::exists(raw) ? raw : raw + QStringLiteral(".xz");
        const QFileInfo info(dictionary.path);
        if (!info.isFile()) return;
        dictionary.bytes = info.size();
        const auto entry = cache.value(QDir(root).relativeFilePath(dictionary.path)).toObject();
        if (entry.value(QStringLiteral("bytes")).toDouble(-1) == dictionary.bytes
            && entry.value(QStringLiteral("modified")).toString() == QString::number(info.lastModified().toMSecsSinceEpoch())) {
            dictionary.words = qint64(entry.value(QStringLiteral("words")).toDouble(-1));
            dictionary.sha256 = entry.value(QStringLiteral("sha256")).toString().toLatin1();
            dictionary.catalogueHash = entry.value(QStringLiteral("catalogueHash")).toString().toLatin1();
            const int mask = entry.value("sections").toInt(-1);
            if (!(mask & ~0x1fff8)) dictionary.sections.mask = mask;
            dictionary.sections.header = QByteArray::fromBase64(entry.value("sectionHeader").toString().toLatin1());
        }
        result.append(dictionary);
    };
    for (const auto &heading : headings(root)) append({heading, QStringLiteral("language"), {}, 0, -1, {}});
    for (qsizetype i = 1; i < kinds.size(); ++i) {
        QString label = kinds[i];
        label.replace(QLatin1Char('_'), QLatin1Char(' '));
        label[0] = label[0].toUpper();
        append({label, kinds[i], {}, 0, -1, {}});
    }
    std::sort(result.begin(), result.end(), [](const auto &a, const auto &b) { return a.heading.localeAwareCompare(b.heading) < 0; });
    return result;
}
bool containsDictionary(const QString &root, const Dictionary &dictionary) {
    const QString path = dictionaryPath(root, dictionary);
    return QFileInfo::exists(path) || QFileInfo::exists(path + QStringLiteral(".xz"));
}
std::shared_ptr<PreparedImport> prepareImport(const QString &root, const QString &source,
        const QByteArray &expectedHash, qint64 expectedBytes, const std::atomic_bool &cancel, const Progress &progress, const QString &sourceName) {
    recoverPendingMutation(root);
    ensureRoot(root);
    auto prepared = std::make_shared<PreparedImport>();
    prepared->directory = std::make_unique<QTemporaryDir>(QDir(root).filePath(QStringLiteral(".import-XXXXXX")));
    if (!prepared->directory->isValid()) fail(QStringLiteral("Cannot create a temporary dictionary file in this folder."));
    QFile input(source);
    if (!input.open(QIODevice::ReadOnly)) fail(QStringLiteral("Cannot read the selected file: %1").arg(input.errorString()));
    if (expectedBytes >= 0 && input.size() != expectedBytes) fail(QStringLiteral("The download size does not match the catalogue. Refresh the catalogue and try again."));
    const qint64 maximum = availableBytes(root);
    if (input.size() > maximum) fail(QStringLiteral("There is not enough free space to import this dictionary."));
    const bool compressed = input.peek(6) == QByteArray::fromHex("fd377a585a00");
    const QString copied = prepared->directory->filePath(compressed ? QStringLiteral("dictionary.wikblb.xz") : QStringLiteral("dictionary.wikblb"));
    QFile output(copied);
    if (!output.open(QIODevice::WriteOnly)) fail(output.errorString());
    QCryptographicHash hash(QCryptographicHash::Sha256);
    qint64 total = 0;
    while (!input.atEnd()) {
        checkCancel(cancel);
        const QByteArray bytes = input.read(256 * 1024);
        if (bytes.isEmpty() && input.error() != QFileDevice::NoError) fail(input.errorString());
        total += bytes.size();
        if (total > maximum) fail(QStringLiteral("There is not enough free space to import this dictionary."));
        if (output.write(bytes) != bytes.size()) fail(output.errorString());
        hash.addData(bytes);
        progress(QStringLiteral("Copying dictionary"), total, input.size());
    }
    output.close();
    if (output.error() != QFileDevice::NoError) fail(output.errorString());
    const QByteArray actualHash = hash.result().toHex();
    if (!expectedHash.isEmpty() && actualHash != expectedHash.toLower())
        fail(QStringLiteral("The dictionary checksum does not match. Refresh the catalogue and try again."));
    QString validationPath = copied;
    if (compressed) {
        validationPath = prepared->directory->filePath(QStringLiteral("unpacked.wikblb"));
        decompress(copied, validationPath, root, cancel, progress);
    }
    prepared->dictionary = validate(validationPath, cancel, progress, !expectedHash.isEmpty() && sourceName.endsWith(".wdb"));
    const QString originalName = sourceName.isEmpty() ? QFileInfo(source).fileName() : QFileInfo(sourceName).fileName();
    // Preserve the first installed heading and all its bookmarks. Another
    // edition can publish the same heading. Qualify the incoming one only,
    // without changing its published bytes or relying on a disposable cache.
    static const QRegularExpression archive(QStringLiteral("^([a-z_]+)wiktionary-[0-9]{8}[.](?:wdb|zip)$"));
    const auto edition = archive.match(originalName).captured(1);
    if (!sourceName.isEmpty() && !edition.isEmpty() && prepared->dictionary.kind == "language") {
        auto qualified = prepared->dictionary;
        qualified.definitionLanguage = edition;
        qualified.heading += QStringLiteral(" → ") + edition;
        if (edition != "en" || containsDictionary(root, prepared->dictionary) || containsDictionary(root, qualified)) {
            auto local = qualified;
            local.definitionLanguage.clear();
            if (containsDictionary(root, local)) fail(QStringLiteral("A local dictionary already uses this edition label."));
            prepared->dictionary = std::move(qualified);
        }
    }
    prepared->editionGroup = editionGroup(originalName);
    if (!prepared->editionGroup.isEmpty() && originalName != prepared->editionGroup + QChar('-') +
            QFileInfo(dictionaryPath(root, prepared->dictionary)).fileName() + (compressed ? QStringLiteral(".xz") : QString()))
        fail(QStringLiteral("The release filename does not match the dictionary it contains."));
    if (prepared->editionGroup.isEmpty() && sourceName.isEmpty())
        prepared->editionGroup = localPublicationEdition(source, prepared->dictionary, compressed, actualHash, total);
    checkEditionGroup(root, prepared->editionGroup);
    if (compressed) QFile::remove(validationPath);
    prepared->dictionary.sha256 = actualHash;
    prepared->dictionary.bytes = total;
    prepared->dictionary.path = dictionaryPath(root, prepared->dictionary) + (compressed ? QStringLiteral(".xz") : QString());
    prepared->stagedFile = copied;
    checkCancel(cancel);
    return prepared;
}
void commitImport(const QString &root, PreparedImport &prepared) {
    recoverPendingMutation(root);
    ensureRoot(root);
    QLockFile lock(QDir(root).filePath(QStringLiteral(".library.lock")));
    if (!lock.tryLock()) fail(QStringLiteral("Another dictionary operation is using this folder. Try again when it finishes."));
    recoverMutationLocked(root);
    checkEditionGroup(root, prepared.editionGroup);
    QStringList languages = headings(root);
    const auto &dictionary = prepared.dictionary;
    if (dictionary.kind == QStringLiteral("language") && !languages.contains(dictionary.heading)) languages.append(dictionary.heading);
    const QString raw = dictionaryPath(root, dictionary);
    if (!QDir().mkpath(QFileInfo(raw).absolutePath())) fail(QStringLiteral("Cannot create the language folder."));
    QSaveFile index(QDir(root).filePath(QStringLiteral("languages.tsv")));
    const QByteArray content = manifest(languages);
    if (!index.open(QIODevice::WriteOnly) || index.write(content) != content.size()) fail(QStringLiteral("Cannot update the dictionary list: %1").arg(index.errorString()));
    const QString markerPath = QDir(root).filePath(QStringLiteral(".desktop-edition"));
    const bool needsMarker = !prepared.editionGroup.isEmpty() && installedEditionGroup(root).isEmpty();
    QSaveFile marker(markerPath);
    if (needsMarker) {
        const QByteArray bytes = prepared.editionGroup.toUtf8() + '\n';
        if (!marker.open(QIODevice::WriteOnly) || marker.write(bytes) != bytes.size()) fail(QStringLiteral("Cannot save the dictionary edition."));
    }
    detail::beginMutation(root, *prepared.directory, {raw, raw + QStringLiteral(".xz")},
                          prepared.replacing ? &*prepared.replacing : nullptr);
    QList<QPair<QString, QString>> backups;
    try {
        qsizetype position = 0;
        for (const QString &old : {raw, raw + QStringLiteral(".xz")}) {
            const QString backupName = QStringLiteral("previous-%1").arg(position++);
            if (!QFileInfo::exists(old)) continue;
            if (QFileInfo(old).isSymLink()) fail(QStringLiteral("Cannot replace a dictionary that is a symbolic link."));
            const QString backup = prepared.directory->filePath(backupName);
            if (!QFile::rename(old, backup)) fail(QStringLiteral("Cannot replace the existing dictionary. Check folder permissions."));
            backups.append({old, backup});
        }
        if (!QFile::rename(prepared.stagedFile, dictionary.path)) fail(QStringLiteral("Cannot finish installing the dictionary. Check folder permissions."));
        if (needsMarker) {
            if (!marker.commit()) fail(QStringLiteral("Cannot finish saving the dictionary edition."));
        }
        if (!index.commit()) fail(QStringLiteral("Cannot finish updating the dictionary list: %1").arg(index.errorString()));
        auto cache = metadata(root);
        for (const auto &backup : backups) {
            cache.remove(QDir(root).relativeFilePath(backup.first));
            clearDerivedIndex(backup.first);
        }
        QJsonObject entry;
        entry.insert(QStringLiteral("bytes"), double(dictionary.bytes));
        entry.insert(QStringLiteral("words"), double(dictionary.words));
        entry.insert(QStringLiteral("sha256"), QString::fromLatin1(dictionary.sha256));
        if (!dictionary.catalogueHash.isEmpty()) entry.insert(QStringLiteral("catalogueHash"), QString::fromLatin1(dictionary.catalogueHash));
        if (dictionary.sections.mask >= 0) entry.insert("sections", dictionary.sections.mask);
        if (!dictionary.sections.header.isEmpty()) entry.insert("sectionHeader", QString::fromLatin1(dictionary.sections.header.toBase64()));
        entry.insert(QStringLiteral("modified"), QString::number(QFileInfo(dictionary.path).lastModified().toMSecsSinceEpoch()));
        cache.insert(QDir(root).relativeFilePath(dictionary.path), entry);
        saveMetadata(root, cache);
        finishMutationLocked(root);
        prepared.directory->setAutoRemove(true);
    } catch (...) {
        recoverMutationLocked(root);
        throw;
    }
}
void removeDictionary(const QString &root, const Dictionary &dictionary) {
    recoverPendingMutation(root);
    ensureRoot(root);
    QLockFile lock(QDir(root).filePath(QStringLiteral(".library.lock")));
    if (!lock.tryLock()) fail(QStringLiteral("Another dictionary operation is using this folder. Try again when it finishes."));
    recoverMutationLocked(root);
    QStringList languages = headings(root);
    if (dictionary.kind == QStringLiteral("language")) languages.removeAll(dictionary.heading);
    QTemporaryDir removed(QDir(root).filePath(QStringLiteral(".remove-XXXXXX")));
    if (!removed.isValid()) fail(QStringLiteral("Cannot prepare removal. Check folder permissions."));
    const QString raw = dictionaryPath(root, dictionary);
    QSaveFile index(QDir(root).filePath(QStringLiteral("languages.tsv")));
    const QByteArray content = manifest(languages);
    if (!index.open(QIODevice::WriteOnly) || index.write(content) != content.size()) fail(QStringLiteral("Cannot update the dictionary list."));
    detail::beginMutation(root, removed, {raw, raw + QStringLiteral(".xz")});
    QList<QPair<QString, QString>> backups;
    try {
        qsizetype position = 0;
        for (const QString &old : {raw, raw + QStringLiteral(".xz")}) {
            const QString backupName = QStringLiteral("previous-%1").arg(position++);
            if (!QFileInfo::exists(old)) continue;
            if (QFileInfo(old).isSymLink()) fail(QStringLiteral("Cannot remove a dictionary that is a symbolic link."));
            const QString backup = removed.filePath(backupName);
            if (!QFile::rename(old, backup)) fail(QStringLiteral("Cannot remove this dictionary. Check folder permissions."));
            backups.append({old, backup});
        }
        if (!index.commit()) fail(QStringLiteral("Cannot finish updating the dictionary list."));
        auto cache = metadata(root);
        for (const auto &backup : backups) {
            cache.remove(QDir(root).relativeFilePath(backup.first));
            clearDerivedIndex(backup.first);
        }
        saveMetadata(root, cache);
        finishMutationLocked(root);
        removed.setAutoRemove(true);
    } catch (...) {
        recoverMutationLocked(root);
        throw;
    }
}
}
