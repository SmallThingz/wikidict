#include "SemanticHtml.hpp"
#include "FlowConstruction.hpp"
#include <QApplication>
#include <QSettings>
#include <QTemporaryDir>
#include <QJsonDocument>
#include <cstdio>
#include <QDir>
#include <QPainter>
#include <stdexcept>
static unsigned checks=0;
static const char *phase = "startup";
static void enterPhase(const char *value) {
    phase = value;
    std::fprintf(stderr, "phase=%s checks=%u\n", phase, checks);
    std::fflush(stderr);
}
static void checkAt(bool ok, unsigned line) {
    ++checks;
    if (!ok) throw std::runtime_error("cell paint check failed at line " + std::to_string(line));
}
#define check(value) checkAt((value), __LINE__)
template<class F> static void refuses(F f) { bool rejected=false; try { f(); } catch(const std::runtime_error&) { rejected=true; } check(rejected); }
static QJsonObject cell(const QJsonValue &alternates) {
    return {{"header",true},{"rowspan",1},{"colspan",1},{"background","#e8eeff"},{"spans",QJsonArray{QJsonObject{{"kind","link"},{"text","Sun"},{"target","Sun"}}}},
        {"style",QJsonObject{{"background_alternates",alternates}}}};
}
int main(int argc,char **argv) {
  try {
    const auto temporaryRoot = QDir::currentPath() + "/.tmp";
    if (!QDir().mkpath(temporaryRoot)) return 2;
    QTemporaryDir temporary(temporaryRoot + "/native-cell-paint-XXXXXX");
    if (!temporary.isValid()) return 2;
    const auto isolated = temporary.path() + "/config";
    for (const auto &suffix : {"config", "cache", "data", "runtime"})
        if (!QDir().mkpath(temporary.path() + "/" + suffix)) return 2;
    qputenv("XDG_CONFIG_HOME", isolated.toUtf8());
    qputenv("XDG_CACHE_HOME", (temporary.path() + "/cache").toUtf8());
    qputenv("XDG_DATA_HOME", (temporary.path() + "/data").toUtf8());
    qputenv("XDG_RUNTIME_DIR", (temporary.path() + "/runtime").toUtf8());
    QFile::setPermissions(temporary.path() + "/runtime",
        QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);
    for(auto scope:{QSettings::UserScope,QSettings::SystemScope})
        for(auto format:{QSettings::NativeFormat,QSettings::IniFormat})
            QSettings::setPath(format,scope,isolated);
    QCoreApplication::setOrganizationName("WikidictTest");
    QCoreApplication::setApplicationName("CellPaint");
    QSettings explicitSettings("WikidictTest","CellPaint"),defaultSettings;
    check(explicitSettings.fileName().startsWith(isolated+"/"));
    check(defaultSettings.fileName().startsWith(isolated+"/"));
    QApplication app(argc,argv);
    enterPhase("value controls");
    using Mode=SemanticHtml::CellPaintMode;
    const auto original=cell(QJsonObject{{"dark",0x1b223d},{"print",0xf1f4fd}});
    const auto bytes=QJsonDocument(original).toJson(QJsonDocument::Compact);
    check(SemanticHtml::cellBackground(original,Mode::Light)=="#e8eeff");
    check(SemanticHtml::cellBackground(original,Mode::Dark)=="#1b223d");
    check(SemanticHtml::cellBackground(original,Mode::Print)=="#f1f4fd");
    for(auto mode:{Mode::Light,Mode::Dark,Mode::Print}) {
        check(SemanticHtml::cellBackground(QJsonObject{},mode).isUndefined());
        check(SemanticHtml::cellBackground(QJsonObject{{"background",QJsonValue(QJsonValue::Null)}},mode).isNull());
        check(SemanticHtml::cellBackground(QJsonObject{{"background","#123456"}},mode)=="#123456");
    }
    check(SemanticHtml::cellBackground(cell(QJsonObject{{"dark",0}}),Mode::Dark)=="#000000");
    check(SemanticHtml::cellBackground(cell(QJsonObject{{"print",0xffffff}}),Mode::Print)=="#ffffff");
    check(SemanticHtml::cellBackground(cell(QJsonObject{{"dark",0}}),Mode::Print)=="#e8eeff");
    check(SemanticHtml::cellBackground(cell(QJsonObject{{"print",0}}),Mode::Dark)=="#e8eeff");
    const QJsonArray invalid{QJsonObject{},QJsonValue(QJsonValue::Null),true,5,"#000000",QJsonArray{},
        QJsonObject{{"unknown",0}},QJsonObject{{"dark",0},{"unknown",1}},
        QJsonObject{{"dark",-1}},QJsonObject{{"dark",16777216}},QJsonObject{{"dark",0.5}},
        QJsonObject{{"dark","123"}},QJsonObject{{"dark",false}},QJsonObject{{"dark",QJsonValue(QJsonValue::Null)}},
        QJsonObject{{"dark",0},{"print",-1}},QJsonObject{{"dark",0},{"print","0"}},
        QJsonObject{{"dark",0},{"print",0},{"unknown",0}}};
    for(auto value:invalid)for(auto mode:{Mode::Light,Mode::Dark,Mode::Print})
        refuses([&]{SemanticHtml::cellBackground(cell(value),mode);});
    for(auto badDay:QJsonArray{QJsonValue(QJsonValue::Null),"#E8EEFF","#fff","rgb(0,0,0)",0,true}) {
        auto bad=original;bad.insert("background",badDay);
        refuses([&]{SemanticHtml::cellBackground(bad,Mode::Dark);});
    }
    auto absentDay=original;absentDay.remove("background");
    refuses([&]{SemanticHtml::cellBackground(absentDay,Mode::Print);});
    QTextDocument scheme;
    check(SemanticHtml::cellPaintMode(&scheme)==Mode::Light);
    scheme.setProperty(SemanticHtml::imageDarkThemeProperty,true);
    check(SemanticHtml::cellPaintMode(&scheme)==Mode::Dark);
    scheme.setProperty(SemanticHtml::imageDarkThemeProperty,"true");
    refuses([&]{SemanticHtml::cellPaintMode(&scheme);});

    // Use the normal marker/import/materializer. Deliberately seed the wrong
    // day HTML brush: the native source-cell owner must select the dark brush.
    const QJsonObject body{{"header",false},{"rowspan",1},{"colspan",1},{"spans",QJsonArray{QJsonObject{{"kind","text"},{"text","body"}}}}};
    const QJsonObject table{{"rows",QJsonArray{QJsonObject{{"cells",QJsonArray{original}}},
        QJsonObject{{"cells",QJsonArray{body}}}}},{"caption",QJsonArray{}},
        {"geometry",QJsonObject{{"border",0},{"cell_padding",0},{"cell_spacing",0}}}};
    const auto tableBytes=QJsonDocument(table).toJson(QJsonDocument::Compact);
    enterPhase("direct table");
    for(bool dark:{false,true,false}) {
        QTextDocument document;document.setProperty(SemanticHtml::imageDarkThemeProperty,dark);
        QVector<SemanticHtml::TableInfo> records;int count=0;
        enterPhase("direct marker");
        const auto html=SemanticHtml::tableStyleMarker(table,12,0)+
            QStringLiteral("<table border='0'><tr><th style='background:#e8eeff'><a href='wikidict:Sun'>Sun</a></th></tr><tr><td>body</td></tr></table>");
        enterPhase("direct prepare");
        const auto imported=SemanticHtml::prepareTables(html,records,count);
        check(count==1 && records.size()==1);
        check(records[0].value.value("rows").toArray()[0].toArray()[0].toObject().value("background")=="#e8eeff");
        document.setHtml(imported);const auto raw=document.toRawText();
        enterPhase("direct normalize");
        SemanticHtml::normalizeTables(&document,records,count);
        QTextTable *grid=nullptr;for(auto *frame:document.rootFrame()->childFrames())
            if(auto *t=qobject_cast<QTextTable*>(frame))grid=t;
        check(grid && grid->rows()==2 && grid->columns()==1);
        check(grid->cellAt(0,0).format().background().color()==QColor(dark?"#1b223d":"#e8eeff"));
        check(grid->cellAt(1,0).format().background().style()==Qt::NoBrush);
        for(int width:{320,960,320}) {
            document.setTextWidth(width);document.size();
            check(grid->cellAt(0,0).format().background().color()==QColor(dark?"#1b223d":"#e8eeff"));
            check(document.toRawText()==raw);
            const auto size = document.size().toSize();
            check(size.width() > 0 && size.width() <= 1024 && size.height() > 0 && size.height() <= 1024);
            QImage painted(size, QImage::Format_ARGB32_Premultiplied);
            painted.fill(Qt::white);
            { QPainter painter(&painted); document.drawContents(&painter); }
            const auto wanted = QColor(dark ? "#1b223d" : "#e8eeff").rgba();
            unsigned coloredPixels = 0;
            for (int y = 0; y < painted.height(); ++y) {
                const auto *line = reinterpret_cast<const QRgb *>(painted.constScanLine(y));
                for (int x = 0; x < painted.width(); ++x) coloredPixels += line[x] == wanted;
            }
            check(coloredPixels > 16);
        }
        bool target=false;for(auto block=document.begin();block.isValid();block=block.next())
            for(auto it=block.begin();!it.atEnd();++it)if(it.fragment().charFormat().anchorHref()=="wikidict:Sun")target=true;
        check(target);
    }
    // Flow imports structure through a temporary document. Its selected theme
    // must survive that boundary before the table formats are copied.
    enterPhase("flow table");
    for (bool dark : {false, true, false}) {
        QTextDocument document;
        document.setLayoutEnabled(false);
        document.setProperty(SemanticHtml::imageDarkThemeProperty, dark);
        document.setDefaultFont(QFont("DejaVu Sans", 12));
        check(document.documentLayout()->property("_wikidictSourceProvenanceCapability").toString()
            == "wikidict.source-provenance/1");
        FlowConstruction::RenderContext context;
        context.language = "en";
        context.pointSize = 12;
        context.normalBodyEm = 16;
        const QJsonObject role{{"kind", "container"}, {"spans", QJsonArray{}},
            {"container", QJsonObject{{"blocks", QJsonArray{QJsonObject{{"kind", "table"}, {"table", table}}}}}}};
        check(document.documentLayout()->property("_wikidictPlainContainerCapability").toString()
            == "wikidict.plain-container/1");
        enterPhase("flow marker");
        const auto html = SemanticHtml::tableStyleMarker(table, 12, 0)
            + QStringLiteral("<table border='0'><tr><th style='background:#e8eeff'>"
                "<a href='wikidict:Sun'>Sun</a></th></tr><tr><td>body</td></tr></table>");
        enterPhase("flow placeholder");
        const auto placeholder = FlowConstruction::placeholder(role, {html, {}}, context);
        enterPhase("flow outer import");
        SemanticHtml::setHtml(&document, "<p>Prefix:</p><p>" + placeholder + "</p>");
        enterPhase("flow expansion");
        QVector<QPointer<QTextFrame>> containers;
        const auto owners = FlowConstruction::expand(&document, &containers, dark);
        check(owners.isEmpty() && containers.size() == 1 && containers[0]);
        enterPhase("flow copied table");
        const auto title = document.find("Sun");
        check(!title.isNull() && title.charFormat().anchorHref() == "wikidict:Sun");
        auto *grid = title.currentTable();
        check(grid && grid->rows() == 2 && grid->columns() == 1);
        check(grid->cellAt(0, 0).format().background().color() == QColor(dark ? "#1b223d" : "#e8eeff"));
        check(document.toPlainText().contains("Prefix:") && document.toPlainText().contains("body"));
        check(!document.isLayoutEnabled());
    }
    enterPhase("final refusals");
    auto invalidCell=cell(QJsonObject{{"dark",0},{"print",-1}});
    auto invalidTable=table;invalidTable.insert("rows",QJsonArray{QJsonObject{{"cells",QJsonArray{invalidCell}}}});
    refuses([&]{SemanticHtml::tableStyleMarker(invalidTable,12,0);});
    check(QJsonDocument(original).toJson(QJsonDocument::Compact)==bytes);
    check(QJsonDocument(table).toJson(QJsonDocument::Compact)==tableBytes);
    std::printf("{\"passed\":true,\"checks\":%u,\"native_tables\":3,\"flow_tables\":3,\"pixel_reflows\":9,\"whole_grant\":false}\n", checks);
  } catch (const std::exception &error) {
      std::fprintf(stderr, "phase=%s checks=%u error=%s\n", phase, checks, error.what());
      return 1;
  }
  return 0;
}
