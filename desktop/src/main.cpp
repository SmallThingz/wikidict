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
int lookup(QString root, const QString &word, bool json, bool search, bool answer) {
    if (root.isEmpty()) root = QSettings().value("reader/root",
        QStandardPaths::writableLocation(QStandardPaths::AppDataLocation) + "/dictionaries").toString();
    DictApi api(root);
    api.select({}, "library");
    auto result = search ? api.search(word) : api.lookup(word);
    auto data = QJsonDocument::fromJson(result).object();
    if (!answer && !search && data["entries"].toArray().isEmpty()) {
        result = api.search(word);
        data = QJsonDocument::fromJson(result).object();
    }
    const bool found = data["total_matches"].toInteger() > 0;
    if (json) {
        if (std::fwrite(result.constData(), 1, result.size(), stdout) != size_t(result.size()) ||
            std::putchar('\n') == EOF) return 2;
        return found ? 0 : 1;
    }
    if (!found) {
        std::fputs("No match\n", stderr);
        return 1;
    }
    QTextStream out(stdout);
    for (const QJsonValue match : data["matches"].toArray())
        out << match["title"].toString() << " (" << match["language"].toString() << ")\n";
    const auto entries = data["entries"].toArray();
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
    bool window = false, cli = false, help = false;
    for (int i = 1; i < argc; ++i) {
        const std::string_view arg(argv[i]);
        if (arg == "--") {
            if (argc - i != 2) {
                std::fputs("Expected exactly one argument after --\n", stderr);
                return 2;
            }
            break;
        }
        if (arg == "--root" || arg == "-r") { ++i; continue; }
        if (arg == "--gui" || arg == "--quick") window = true;
        if (arg == "--search" || arg == "--answer" || arg == "--json" || arg == "--cli") cli = true;
        if (arg == "--help" || arg == "-h" || arg == "--version" || arg == "-v" || arg == "--help-all") help = true;
    }
    const bool terminal = !window || cli || help;
    std::unique_ptr<QCoreApplication> app;
    if (terminal) app = std::make_unique<QCoreApplication>(argc, argv);
    else app = std::make_unique<QApplication>(argc, argv);
    app->setOrganizationName("SmallThingz");
    app->setApplicationName("Dict");
    app->setApplicationVersion("0.1.0");

    QCommandLineParser parser;
    parser.setApplicationDescription("Print a definition or suggest nearby words. Use -- before a literal query such as --help.");
    parser.addHelpOption();
    parser.addVersionOption();
    parser.addOptions({
        {{"r", "root"}, "Dictionary folder (default: last opened folder).", "path"},
        {"gui", "Open the full dictionary window."},
        {"quick", "Open a floating definition search."},
        {"cli", "Terminal mode (default). Exit 0 for a match, 1 for no match, 2 for an error."},
        {"search", "List matching words, including exact matches."},
        {"answer", "Only print an exact definition."},
        {"json", "Print definitions or results as UTF-8 JSON."},
        {"smoke", "Validate GUI startup and exit."}
    });
    parser.addPositionalArgument("word", "Word or phrase to look up.", "[word]");
    parser.process(*app);
    const auto args = parser.positionalArguments();
    if (args.size() > 1 || (parser.isSet("search") && parser.isSet("answer")) ||
        (parser.isSet("gui") && parser.isSet("quick")) || (cli && window)) {
        std::fputs("Use one mode and one quoted query. See wikidict --help.\n", stderr);
        return 2;
    }
    const auto word = args.value(0);
    const auto root = parser.value("root");
    if (terminal) {
        if (word.trimmed().isEmpty() || parser.isSet("quick") || parser.isSet("smoke")) {
            std::fputs("Usage: wikidict [--search | --answer] [--json] [--root path] [--] word\n", stderr);
            return 2;
        }
        return lookup(root, word, parser.isSet("json"), parser.isSet("search"), parser.isSet("answer"));
    }
    auto &gui = static_cast<QApplication &>(*app);
    smallthingz::DesktopUi desktop(gui);
    gui.setWindowIcon(QIcon(":/wikidict.svg"));
    gui.setDesktopFileName(parser.isSet("quick") ? "org.smallthingz.wikidict.quick" : "org.smallthingz.wikidict");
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
