#include <smallthingz/desktop_ui.hpp>
#include "MainWindow.hpp"
#include "QuickLookup.hpp"

#include <QApplication>
#include <QCommandLineParser>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMessageBox>
#include <QSettings>
#include <QStandardPaths>
#include <QTextStream>
#include <QTimer>
#include <cstdio>
#include <memory>
#include <string_view>

namespace {
int lookup(QString root, const QString &word, bool json) {
    if (root.isEmpty()) root = QSettings().value("reader/root",
        QStandardPaths::writableLocation(QStandardPaths::AppDataLocation) + "/dictionaries").toString();
    DictApi api(root);
    api.select({}, "library");
    const auto result = api.lookup(word);
    if (json) {
        if (std::fwrite(result.constData(), 1, result.size(), stdout) != size_t(result.size()) ||
            std::putchar('\n') == EOF) return 2;
        return QJsonDocument::fromJson(result).object()["total_matches"].toInteger() ? 0 : 1;
    }
    const auto entries = QJsonDocument::fromJson(result).object()["entries"].toArray();
    if (entries.isEmpty()) {
        std::fputs("No match\n", stderr);
        return 1;
    }
    QTextStream out(stdout);
    for (const QJsonValue entry : entries) {
        out << entry["title"].toString() << " (" << entry["language"].toString() << ")\n";
        for (const QJsonValue section : entry["sections"].toArray()) {
            int n = 0;
            for (const QJsonValue block : section["blocks"].toArray()) {
                if (block["kind"] != "definition") continue;
                if (!n) out << section["title"].toString() << '\n';
                out << ++n << ". ";
                for (const QJsonValue span : block["spans"].toArray()) out << span["text"].toString();
                out << '\n';
            }
        }
    }
    out.flush();
    return out.status() == QTextStream::Ok ? 0 : 2;
}

int run(int argc, char **argv) {
    // Decide before QApplication loads a display plugin, even for headless --help.
    bool terminal = false;
    for (int i = 1; i < argc; ++i) {
        const std::string_view arg(argv[i]);
        if (arg == "--") break;
        if (arg == "--root" || arg == "-r") { ++i; continue; }
        if (arg == "--cli" || arg == "--json" || arg == "--help" || arg == "-h" ||
            arg == "--version" || arg == "-v" || arg == "--help-all") terminal = true;
    }
    std::unique_ptr<QCoreApplication> app;
    if (terminal) app = std::make_unique<QCoreApplication>(argc, argv);
    else app = std::make_unique<QApplication>(argc, argv);
    app->setOrganizationName("SmallThingz");
    app->setApplicationName("Dict");
    app->setApplicationVersion("0.1.0");

    QCommandLineParser parser;
    parser.setApplicationDescription("Offline Wiktionary reader. Opens the GUI by default.");
    parser.addHelpOption();
    parser.addVersionOption();
    parser.addOptions({
        {{"r", "root"}, "Dictionary folder (default: last opened folder).", "path"},
        {"quick", "Open a floating definition search."},
        {"cli", "Print definitions. Exit 0 for a match, 1 for no match, 2 for an error."},
        {"json", "Print the full lookup as UTF-8 JSON. Implies --cli."},
        {"smoke", "Validate GUI startup and exit."}
    });
    parser.addPositionalArgument("word", "Word or phrase to look up.", "[word]");
    parser.process(*app);
    const auto word = parser.positionalArguments().join(' ').trimmed();
    const auto root = parser.value("root");
    if (terminal) {
        if (word.isEmpty() || parser.isSet("quick") || parser.isSet("smoke")) {
            std::fputs("Usage: wikidict --cli [--json] [--root path] -- word\n", stderr);
            return 2;
        }
        return lookup(root, word, parser.isSet("json"));
    }
    auto &gui = static_cast<QApplication &>(*app);
    smallthingz::DesktopUi desktop(gui);
    gui.setWindowIcon(QIcon(":/wikidict.svg"));
    gui.setDesktopFileName("org.smallthingz.wikidict");
    try {
        if (parser.isSet("quick")) {
            QuickLookup lookup(root, word);
            lookup.show();
            if (parser.isSet("smoke")) QTimer::singleShot(0, &gui, &QCoreApplication::quit);
            return gui.exec();
        }
        MainWindow window(desktop, root, word);
        window.show();
        if (parser.isSet("smoke")) {
            auto *ready = new QTimer(&gui);
            QObject::connect(ready, &QTimer::timeout, &gui, [&] { if (!window.isLoading()) gui.quit(); });
            ready->start(50);
            QTimer::singleShot(30000, &gui, [&] { gui.exit(2); });
        }
        return gui.exec();
    } catch (const std::exception &error) {
        QMessageBox::critical(nullptr, "Dict could not start", QString::fromUtf8(error.what()));
        return 2;
    }
}
}

int main(int argc, char **argv) {
    try {
        return run(argc, argv);
    } catch (const std::exception &error) {
        std::fprintf(stderr, "wikidict: %s\n", error.what());
        return 2;
    }
}
