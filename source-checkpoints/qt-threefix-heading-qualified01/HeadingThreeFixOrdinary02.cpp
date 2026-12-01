#include "DictApi.hpp"
#include "HeadingContentDestinations.hpp"
#include "SectionHeading.hpp"
#include "CompiledReferences.hpp"
#include "CompiledInlineAction.hpp"
#include "DescriptionBody.hpp"
#include <QApplication>
#include <QSettings>
#include <QFile>
#include <QJsonDocument>
#include <QList>
#include <QTextDocument>
#include <QTextBlock>
#include <QTextLayout>
#include <algorithm>
#include <cstdio>
#include <stdexcept>

namespace Before {
QJsonArray sectionHeadingSpans(const QJsonObject &section) {
    if (SemanticHtml::present(section.value(QStringLiteral("heading_style")))) {
        SectionHeading::validate(section);
        return section.value(QStringLiteral("blocks")).toArray().first().toObject().value(QStringLiteral("spans")).toArray();
    }
    const QString title = section.value(QStringLiteral("title")).toString();
    const QJsonArray blocks = section.value(QStringLiteral("blocks")).toArray();
    if (blocks.isEmpty()) return {};
    const QJsonObject first = blocks.first().toObject();
    if (first.value(QStringLiteral("kind")).toString() != QStringLiteral("heading") ||
        first.value(QStringLiteral("level")).toInt() != section.value(QStringLiteral("level")).toInt()) return {};
    const QJsonArray spans = first.value(QStringLiteral("spans")).toArray();
    const bool visual = std::any_of(spans.begin(), spans.end(), [](const QJsonValue &value) {
        return SemanticHtml::present(value.toObject().value(QStringLiteral("image")));
    });
    if (title.isEmpty() && !visual) return {};
    QString label;
    bool rich = visual || section.contains(QStringLiteral("heading_content_destination"));
    for (const QJsonValue &value : spans) {
        const QJsonObject span = value.toObject();
        const QString kind = span.value(QStringLiteral("kind")).toString();
        const QString text = span.value(QStringLiteral("text")).toString();
        const QString trail = span.value(QStringLiteral("trail")).toString();
        if (kind == QStringLiteral("line_break")) {
            // The producer has no break trail; noncanonical imported blocks stay in the body.
            if (!trail.isEmpty()) return {};
            label += QChar('\n');
        } else label += text + trail;
        if ((kind == QStringLiteral("link") || kind == QStringLiteral("external_link")) &&
            !span.value(QStringLiteral("target")).toString().isEmpty() && (!text.isEmpty() || !trail.isEmpty()))
            rich = true;
        bool styled = SemanticHtml::present(span.value(QStringLiteral("inline_style"))) || SemanticHtml::present(span.value(QStringLiteral("font_family")));
        rich = rich || styled;
        for (const QString &flag : {QStringLiteral("bold"), QStringLiteral("italic"), QStringLiteral("code"),
             QStringLiteral("small"), QStringLiteral("superscript"), QStringLiteral("subscript"),
             QStringLiteral("strike"), QStringLiteral("underline")})
            styled = styled || span.value(flag).toBool();
        const QJsonValue foreground = span.value(QStringLiteral("foreground"));
        const QString role = span.value(QStringLiteral("role")).toString(QStringLiteral("normal"));
        const QJsonValue background = span.value(QStringLiteral("background"));
        const QJsonValue scale = span.value(QStringLiteral("font_scale"));
        styled = styled || (!scale.isUndefined() && !scale.isNull() && (scale.toDouble(1) != 1
            || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("normal_body")
            || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("css_px")));
        styled = styled || (!foreground.isUndefined() && !foreground.isNull()) ||
            (!background.isUndefined() && !background.isNull()) ||
            !span.value(QStringLiteral("classes")).toString().isEmpty() ||
            !span.value(QStringLiteral("language")).toString().isEmpty() ||
            !span.value(QStringLiteral("direction")).toString().isEmpty() || role != QStringLiteral("normal");
        if (kind == QStringLiteral("text") && !text.isEmpty() &&
            span.value(QStringLiteral("target")).toString().isEmpty() && styled)
            rich = true;
        if ((!span.value(QStringLiteral("explanation")).toString().isEmpty()
             || SemanticHtml::present(span.value(QStringLiteral("tooltip")))) && (!text.isEmpty() || !trail.isEmpty()))
            rich = true;
    }
    const auto edgeSpace = [](QChar c) {
        return c == QChar(' ') || c == QChar('\t') || c == QChar('\r') || c == QChar('\n') || c == QChar(0x00a0);
    };
    qsizetype start = 0, end = label.size();
    while (start < end && edgeSpace(label[start])) ++start;
    while (end > start && edgeSpace(label[end - 1])) --end;
    const bool indented = first.value(QStringLiteral("depth")).toInt() > 0;
    return (rich || indented) && label.mid(start, end - start) == title ? spans : QJsonArray{};
}

struct HeadingDestination {
    QString title;
    QString anchor;
    QString anchorFallback;
    int section;
    int block = -1;
    QString destination{};
    bool cellLocal = false;
};

QJsonValue referenceBlocks(const QJsonObject &reference) {
    const QJsonValue blocks = reference.value(QStringLiteral("blocks"));
    if (!blocks.isUndefined() && !blocks.isNull() &&
        (!blocks.isArray() || !reference.value(QStringLiteral("spans")).isArray() ||
         !reference.value(QStringLiteral("spans")).toArray().isEmpty()))
        throw DictApiError("invalid structured reference");
    return blocks;
}

QString referenceBlockLocation(const QJsonObject &reference, qsizetype index, qsizetype block) {
    return QStringLiteral("reference-%1-item-%2-block-%3")
        .arg(reference.value(QStringLiteral("number")).toInteger()).arg(index).arg(block);
}

QVector<HeadingDestination> headingDestinations(const QJsonObject &entry) {
    QVector<HeadingDestination> result;
    const auto visitBlock = [&](auto &&visit, const QJsonObject &block, const QString &location, int rootBlock, bool cellLocal, int tableDepth, int sectionIndex) -> void {
        if (block.value(QStringLiteral("kind")).toString() == QStringLiteral("heading")) {
            QString label;
            for (const QJsonValue &value : block.value(QStringLiteral("spans")).toArray()) {
                const QJsonObject span = value.toObject();
                label += span.value(QStringLiteral("kind")).toString() == QStringLiteral("line_break") ? QStringLiteral("\n")
                    : span.value(QStringLiteral("text")).toString() + span.value(QStringLiteral("trail")).toString();
            }
            const QString anchor = block.value(QStringLiteral("anchor")).toString();
            const QString fallback = block.value(QStringLiteral("anchor_fallback")).toString();
            if (!label.isEmpty() || !anchor.isEmpty() || !fallback.isEmpty())
                result.append({label, anchor, fallback, sectionIndex, rootBlock, location, cellLocal});
        }
        const auto visitTable = [&](auto &&tables, const QJsonObject &table, const QString &tableLocation, int depth) -> void {
            if (depth > CompiledContent::maxTableDepth) throw DictApiError("nested table depth exceeds presentation limit");
            const QJsonArray rows = table.value(QStringLiteral("rows")).toArray();
            for (qsizetype r = 0; r < rows.size(); ++r) {
                const QJsonArray cells = rows[r].toObject().value(QStringLiteral("cells")).toArray();
                for (qsizetype c = 0; c < cells.size(); ++c) {
                    const QJsonObject cell = cells[c].toObject();
                    const QString cellLocation = tableLocation + QStringLiteral("-row-%1-cell-%2").arg(r).arg(c);
                    const QJsonValue contents = cell.value(QStringLiteral("blocks"));
                    if (!contents.isUndefined() && !contents.isNull()) {
                        if (!contents.isArray() || !cell.value(QStringLiteral("spans")).toArray().isEmpty() ||
                            (!cell.value(QStringLiteral("nested_table")).isUndefined() && !cell.value(QStringLiteral("nested_table")).isNull()))
                            throw DictApiError("invalid ordered table cell");
                        const QJsonArray blocks = contents.toArray();
                        for (qsizetype n = 0; n < blocks.size(); ++n)
                            visit(visit, blocks[n].toObject(), cellLocation + QStringLiteral("-block-%1").arg(n), rootBlock, true, depth + 1, sectionIndex);
                    } else if (cell.value(QStringLiteral("nested_table")).isObject()) {
                        tables(tables, cell.value(QStringLiteral("nested_table")).toObject(), cellLocation + QStringLiteral("-table"), depth + 1);
                    }
                }
            }
        };
        if (block.value(QStringLiteral("table")).isObject())
            visitTable(visitTable, block.value(QStringLiteral("table")).toObject(), location, tableDepth);
    };
    const QJsonArray sections = entry.value(QStringLiteral("sections")).toArray();
    for (qsizetype i = 0; i < sections.size(); ++i) {
        const QJsonObject section = sections[i].toObject();
        const QString title = section.value(QStringLiteral("title")).toString();
        if (!title.isEmpty() || !section.value(QStringLiteral("anchor")).toString().isEmpty() || !section.value(QStringLiteral("anchor_fallback")).toString().isEmpty()) result.append({title, section.value(QStringLiteral("anchor")).toString(), section.value(QStringLiteral("anchor_fallback")).toString(), int(i)});
        const bool companion = !sectionHeadingSpans(section).isEmpty();
        const QJsonArray blocks = section.value(QStringLiteral("blocks")).toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j) {
            if (j == 0 && companion) continue;
            visitBlock(visitBlock, blocks[j].toObject(), QStringLiteral("block-%1-%2").arg(i).arg(j), int(j), false, 1, int(i));
        }
    }
    const QJsonArray references = entry.value(QStringLiteral("references")).toArray();
    for (qsizetype i = 0; i < references.size(); ++i) {
        const QJsonObject reference = references[i].toObject();
        const QJsonValue contents = referenceBlocks(reference);
        if (contents.isUndefined() || contents.isNull()) continue;
        const QJsonArray blocks = contents.toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j)
            visitBlock(visitBlock, blocks[j].toObject(), referenceBlockLocation(reference, i, j), int(j), true, 1, -1);
    }
    return result;
}

QMap<int, QString> headingContentDestinations(const QJsonObject &entry) {
    QSet<QString> reserved{QStringLiteral("wikidict-private-entry-body-begin/1"),
                           QStringLiteral("wikidict-private-entry-body-end/1")};
    for (const auto &heading : headingDestinations(entry)) {
        for (const auto &name : {heading.anchor, heading.anchorFallback, heading.destination})
            if (!name.isEmpty()) reserved.insert(name);
        // The ordinary legacy label route is also an actual destination.
        if (!heading.title.isEmpty()) {
            reserved.insert(heading.title);
            auto underscored = heading.title; underscored.replace(QChar(' '), QChar('_'));
            reserved.insert(underscored);
        }
    }
    const auto sections = entry.value("sections").toArray();
    for (qsizetype i = 0; i < sections.size(); ++i) {
        reserved.insert(QStringLiteral("section-%1").arg(i));
        const auto blocks = sections[i].toObject().value("blocks").toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j) reserved.insert(QStringLiteral("block-%1-%2").arg(i).arg(j));
    }
    for (const auto &raw : entry.value("references").toArray())
        reserved.insert(QStringLiteral("reference-%1").arg(raw.toObject().value("number").toInteger()));
    const auto references = CompiledReferences::validate(entry);
    for (auto it = references.citationSections.begin(); it != references.citationSections.end(); ++it) reserved.insert(it.key());
    for (auto it = references.referenceSections.begin(); it != references.referenceSections.end(); ++it) reserved.insert(it.key());
    return HeadingContentDestinations::validate(entry, reserved);
}

// Layout whitespace has no words, actions or formatting metadata. In a
// section-heading edge it duplicates the enclosing block boundary; in an
// ordinary depth-zero paragraph it must not manufacture another empty block.
// Explicit code/Poem/NBSP/bidi/media metadata never takes this display path.
bool ordinaryLayoutWhitespaceSpan(const QJsonObject &span, bool allowBreak) {
    if (SemanticHtml::present(span.value(QStringLiteral("image")))
        || SemanticHtml::present(span.value(QStringLiteral("ruby")))
        || SemanticHtml::present(span.value(QStringLiteral("inline_padding_group")))
        || SemanticHtml::present(span.value(QStringLiteral("inline_box_group")))
        || CompiledInlineAction::present(span)) return false;
    if (SemanticHtml::present(span.value(QStringLiteral("tooltip")))) return false;
    if (SemanticHtml::present(span.value(QStringLiteral("inline_style"))) || SemanticHtml::present(span.value(QStringLiteral("font_family")))) return false;
    const QString kind = span.value(QStringLiteral("kind")).toString();
    if (kind != QStringLiteral("text") && !(allowBreak && kind == QStringLiteral("line_break"))) return false;
    for (const QString &key : {QStringLiteral("target"), QStringLiteral("trail"), QStringLiteral("language"),
         QStringLiteral("classes"), QStringLiteral("direction"), QStringLiteral("explanation")})
        if (!span.value(key).toString().isEmpty()) return false;
    const QJsonValue scale = span.value(QStringLiteral("font_scale"));
    if (!scale.isUndefined() && !scale.isNull() && (scale.toDouble(1) != 1
        || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("normal_body")
            || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("css_px"))) return false;
    const QString role = span.value(QStringLiteral("role")).toString();
    if (!role.isEmpty() && role != QStringLiteral("normal")) return false;
    if (!span.value(QStringLiteral("foreground")).toString().isEmpty() ||
        !span.value(QStringLiteral("background")).toString().isEmpty()) return false;
    for (const QString &key : {QStringLiteral("bold"), QStringLiteral("italic"), QStringLiteral("code"),
         QStringLiteral("small"), QStringLiteral("superscript"), QStringLiteral("subscript"),
         QStringLiteral("strike"), QStringLiteral("underline")})
        if (span.value(key).toBool()) return false;
    for (const QChar c : span.value(QStringLiteral("text")).toString())
        if (c != QChar(' ') && c != QChar('\t') && c != QChar('\r') && c != QChar('\n')) return false;
    return true;
}
QJsonArray compactSectionHeadingDisplaySpans(const QJsonArray &spans) {
    if (SemanticHtml::hasInlineFamily(spans)) return spans;
    qsizetype start = 0, end = spans.size();
    while (start < end && ordinaryLayoutWhitespaceSpan(spans[start].toObject(), true)) ++start;
    while (end > start && ordinaryLayoutWhitespaceSpan(spans[end - 1].toObject(), true)) --end;
    QJsonArray display;
    for (qsizetype i = start; i < end; ++i) display.append(spans[i]);
    return display;
}


}
namespace After {
QJsonArray sectionHeadingSpans(const QJsonObject &section) {
    if (SemanticHtml::present(section.value(QStringLiteral("heading_style")))) {
        SectionHeading::validate(section);
        return section.value(QStringLiteral("blocks")).toArray().first().toObject().value(QStringLiteral("spans")).toArray();
    }
    const QString title = section.value(QStringLiteral("title")).toString();
    const QJsonArray blocks = section.value(QStringLiteral("blocks")).toArray();
    if (blocks.isEmpty()) return {};
    const QJsonObject first = blocks.first().toObject();
    if (SemanticHtml::present(first.value(QStringLiteral("text_align")))) return {};
    if (first.value(QStringLiteral("kind")).toString() != QStringLiteral("heading") ||
        first.value(QStringLiteral("level")).toInt() != section.value(QStringLiteral("level")).toInt()) return {};
    const QJsonArray spans = first.value(QStringLiteral("spans")).toArray();
    const bool visual = std::any_of(spans.begin(), spans.end(), [](const QJsonValue &value) {
        return SemanticHtml::present(value.toObject().value(QStringLiteral("image")));
    });
    if (title.isEmpty() && !visual) return {};
    QString label;
    bool rich = visual || section.contains(QStringLiteral("heading_content_destination"));
    for (const QJsonValue &value : spans) {
        const QJsonObject span = value.toObject();
        const QString kind = span.value(QStringLiteral("kind")).toString();
        const QString text = span.value(QStringLiteral("text")).toString();
        const QString trail = span.value(QStringLiteral("trail")).toString();
        if (kind == QStringLiteral("line_break")) {
            // The producer has no break trail; noncanonical imported blocks stay in the body.
            if (!trail.isEmpty()) return {};
            label += QChar('\n');
        } else label += text + trail;
        if ((kind == QStringLiteral("link") || kind == QStringLiteral("external_link")) &&
            !span.value(QStringLiteral("target")).toString().isEmpty() && (!text.isEmpty() || !trail.isEmpty()))
            rich = true;
        bool styled = SemanticHtml::present(span.value(QStringLiteral("inline_style"))) || SemanticHtml::present(span.value(QStringLiteral("font_family")));
        rich = rich || styled;
        for (const QString &flag : {QStringLiteral("bold"), QStringLiteral("italic"), QStringLiteral("code"),
             QStringLiteral("small"), QStringLiteral("superscript"), QStringLiteral("subscript"),
             QStringLiteral("strike"), QStringLiteral("underline")})
            styled = styled || span.value(flag).toBool();
        const QJsonValue foreground = span.value(QStringLiteral("foreground"));
        const QString role = span.value(QStringLiteral("role")).toString(QStringLiteral("normal"));
        const QJsonValue background = span.value(QStringLiteral("background"));
        const QJsonValue scale = span.value(QStringLiteral("font_scale"));
        styled = styled || (!scale.isUndefined() && !scale.isNull() && (scale.toDouble(1) != 1
            || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("normal_body")
            || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("css_px")));
        styled = styled || (!foreground.isUndefined() && !foreground.isNull()) ||
            (!background.isUndefined() && !background.isNull()) ||
            !span.value(QStringLiteral("classes")).toString().isEmpty() ||
            !span.value(QStringLiteral("language")).toString().isEmpty() ||
            !span.value(QStringLiteral("direction")).toString().isEmpty() || role != QStringLiteral("normal");
        if (kind == QStringLiteral("text") && !text.isEmpty() &&
            span.value(QStringLiteral("target")).toString().isEmpty() && styled)
            rich = true;
        if ((!span.value(QStringLiteral("explanation")).toString().isEmpty()
             || SemanticHtml::present(span.value(QStringLiteral("tooltip")))) && (!text.isEmpty() || !trail.isEmpty()))
            rich = true;
    }
    if (section.contains(QStringLiteral("heading_content_destination"))) {
        // A declared owner is validated by headingContentDestinations(). Its
        // final LF is structural; authored text keeps its exact-first match.
        if (spans.isEmpty()) return {};
        const auto terminal = spans.last().toObject();
        if (terminal.value(QStringLiteral("kind")) != QStringLiteral("line_break")
            || terminal.value(QStringLiteral("text")) != QStringLiteral("\n")
            || !terminal.value(QStringLiteral("trail")).toString().isEmpty()) return {};
        return HeadingContentDestinations::titleMatches(label.chopped(1), title) ? spans : QJsonArray{};
    }
    const auto edgeSpace = [](QChar c) {
        return c == QChar(' ') || c == QChar('\t') || c == QChar('\r') || c == QChar('\n') || c == QChar(0x00a0);
    };
    qsizetype start = 0, end = label.size();
    while (start < end && edgeSpace(label[start])) ++start;
    while (end > start && edgeSpace(label[end - 1])) --end;
    const bool indented = first.value(QStringLiteral("depth")).toInt() > 0;
    return (rich || indented) && label.mid(start, end - start) == title ? spans : QJsonArray{};
}

struct HeadingDestination {
    QString title;
    QString anchor;
    QString anchorFallback;
    int section;
    int block = -1;
    QString destination{};
    bool cellLocal = false;
};

QJsonValue referenceBlocks(const QJsonObject &reference) {
    const QJsonValue blocks = reference.value(QStringLiteral("blocks"));
    if (!blocks.isUndefined() && !blocks.isNull() &&
        (!blocks.isArray() || !reference.value(QStringLiteral("spans")).isArray() ||
         !reference.value(QStringLiteral("spans")).toArray().isEmpty()))
        throw DictApiError("invalid structured reference");
    return blocks;
}

QString referenceBlockLocation(const QJsonObject &reference, qsizetype index, qsizetype block) {
    return QStringLiteral("reference-%1-item-%2-block-%3")
        .arg(reference.value(QStringLiteral("number")).toInteger()).arg(index).arg(block);
}

QVector<HeadingDestination> headingDestinations(const QJsonObject &entry, bool renderedNames = false) {
    QVector<HeadingDestination> result;
    const auto visitBlock = [&](auto &&visit, const QJsonObject &block, const QString &location, int rootBlock, bool cellLocal, int tableDepth, int sectionIndex, int contentDepth = 0) -> void {
        // The reserved-name census follows the same locations as blockHtml.
        // Keep the legacy navigation/menu traversal unchanged.
        if (renderedNames) {
            if (CompiledContent::present(block.value("description_body"))) {
                visit(visit, DescriptionBody::box(block), location, rootBlock, cellLocal, tableDepth, sectionIndex, contentDepth);
                return;
            }
            if (block.value("kind") == QStringLiteral("container") || CompiledContent::present(block.value("container"))) {
                const auto owned = CompiledContent::containerBlock(block);
                const auto next = CompiledContent::Depth{contentDepth, tableDepth - 1}.nestedContent();
                const auto children = owned.value("blocks").toArray();
                for (qsizetype i = 0; i < children.size(); ++i)
                    visit(visit, children[i].toObject(), location + QStringLiteral("/container/%1").arg(i),
                        rootBlock, cellLocal, tableDepth, sectionIndex, next.content);
                return;
            }
            const auto figure = [&](const QJsonObject &owner, int depth) {
                if (!CompiledContent::present(owner.value("caption_blocks"))) return;
                const auto next = CompiledContent::Depth{depth, tableDepth - 1}.nestedContent();
                for (const auto &child : owner.value("caption_blocks").toArray())
                    visit(visit, child.toObject(), {}, rootBlock, cellLocal, tableDepth, sectionIndex, next.content);
            };
            const auto parts = [&](auto &&self, const QJsonArray &values, int depth) -> void {
                for (const auto &raw : values) {
                    const auto part = raw.toObject();
                    if (part.value("kind") == QStringLiteral("figure")) figure(part.value("figure").toObject(), depth);
                    else if (part.value("kind") == QStringLiteral("scope")) {
                        const auto next = CompiledContent::Depth{depth, tableDepth - 1}.nestedContent();
                        self(self, part.value("scope").toObject().value("parts").toArray(), next.content);
                    }
                }
            };
            if (CompiledContent::present(block.value("flow"))) {
                const auto next = CompiledContent::Depth{contentDepth, tableDepth - 1}.nestedContent();
                parts(parts, block.value("flow").toArray(), next.content);
            } else if (CompiledContent::present(block.value("figure"))) figure(block.value("figure").toObject(), contentDepth);
        }
        if (block.value(QStringLiteral("kind")).toString() == QStringLiteral("heading")) {
            QString label;
            for (const QJsonValue &value : block.value(QStringLiteral("spans")).toArray()) {
                const QJsonObject span = value.toObject();
                label += span.value(QStringLiteral("kind")).toString() == QStringLiteral("line_break") ? QStringLiteral("\n")
                    : span.value(QStringLiteral("text")).toString() + span.value(QStringLiteral("trail")).toString();
            }
            const QString anchor = block.value(QStringLiteral("anchor")).toString();
            const QString fallback = block.value(QStringLiteral("anchor_fallback")).toString();
            if (!label.isEmpty() || !anchor.isEmpty() || !fallback.isEmpty() || (renderedNames && !location.isEmpty()))
                result.append({label, anchor, fallback, sectionIndex, rootBlock, location, cellLocal});
        }
        const auto visitTable = [&](auto &&tables, const QJsonObject &table, const QString &tableLocation, int depth) -> void {
            if (depth > CompiledContent::maxTableDepth) throw DictApiError("nested table depth exceeds presentation limit");
            if (renderedNames && CompiledContent::present(table.value("caption_blocks"))) {
                const auto next = CompiledContent::Depth{contentDepth, depth - 1}.nestedContent();
                const auto disclosure = CompiledContent::tableCaptionDisclosure(table);
                const auto children = table.value("caption_blocks").toArray();
                for (qsizetype i = 0; i < children.size(); ++i) {
                    const auto childLocation = disclosure && !tableLocation.isEmpty()
                        ? tableLocation + QStringLiteral("/caption/%1").arg(i) : QString();
                    visit(visit, children[i].toObject(), childLocation, rootBlock, true, depth + 1, sectionIndex, next.content);
                }
            }
            const QJsonArray rows = table.value(QStringLiteral("rows")).toArray();
            for (qsizetype r = 0; r < rows.size(); ++r) {
                const QJsonArray cells = rows[r].toObject().value(QStringLiteral("cells")).toArray();
                for (qsizetype c = 0; c < cells.size(); ++c) {
                    const QJsonObject cell = cells[c].toObject();
                    const QString cellLocation = renderedNames && tableLocation.isEmpty() ? QString()
                        : tableLocation + QStringLiteral("-row-%1-cell-%2").arg(r).arg(c);
                    const QJsonValue contents = cell.value(QStringLiteral("blocks"));
                    if (!contents.isUndefined() && !contents.isNull()) {
                        if (!contents.isArray() || !cell.value(QStringLiteral("spans")).toArray().isEmpty() ||
                            (!cell.value(QStringLiteral("nested_table")).isUndefined() && !cell.value(QStringLiteral("nested_table")).isNull()))
                            throw DictApiError("invalid ordered table cell");
                        const QJsonArray blocks = contents.toArray();
                        for (qsizetype n = 0; n < blocks.size(); ++n)
                            visit(visit, blocks[n].toObject(), (renderedNames && cellLocation.isEmpty() ? QString() : cellLocation + QStringLiteral("-block-%1").arg(n)), rootBlock, true, depth + 1, sectionIndex, contentDepth);
                    } else if (cell.value(QStringLiteral("nested_table")).isObject()) {
                        tables(tables, cell.value(QStringLiteral("nested_table")).toObject(), (renderedNames && cellLocation.isEmpty() ? QString() : cellLocation + QStringLiteral("-table")), depth + 1);
                    }
                }
            }
        };
        if (block.value(QStringLiteral("table")).isObject())
            visitTable(visitTable, block.value(QStringLiteral("table")).toObject(), location, tableDepth);
    };
    const QJsonArray sections = entry.value(QStringLiteral("sections")).toArray();
    for (qsizetype i = 0; i < sections.size(); ++i) {
        const QJsonObject section = sections[i].toObject();
        const QString title = section.value(QStringLiteral("title")).toString();
        if (!title.isEmpty() || !section.value(QStringLiteral("anchor")).toString().isEmpty() || !section.value(QStringLiteral("anchor_fallback")).toString().isEmpty()) result.append({title, section.value(QStringLiteral("anchor")).toString(), section.value(QStringLiteral("anchor_fallback")).toString(), int(i)});
        const bool companion = !sectionHeadingSpans(section).isEmpty();
        const QJsonArray blocks = section.value(QStringLiteral("blocks")).toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j) {
            if (j == 0 && companion) continue;
            visitBlock(visitBlock, blocks[j].toObject(), QStringLiteral("block-%1-%2").arg(i).arg(j), int(j), false, 1, int(i));
        }
    }
    const QJsonArray references = entry.value(QStringLiteral("references")).toArray();
    for (qsizetype i = 0; i < references.size(); ++i) {
        const QJsonObject reference = references[i].toObject();
        const QJsonValue contents = referenceBlocks(reference);
        if (contents.isUndefined() || contents.isNull()) continue;
        const QJsonArray blocks = contents.toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j)
            visitBlock(visitBlock, blocks[j].toObject(), referenceBlockLocation(reference, i, j), int(j), true, 1, -1);
    }
    return result;
}

QMap<int, QString> headingContentDestinations(const QJsonObject &entry) {
    QSet<QString> reserved{QStringLiteral("wikidict-private-entry-body-begin/1"),
                           QStringLiteral("wikidict-private-entry-body-end/1")};
    for (const auto &heading : headingDestinations(entry)) {
        for (const auto &name : {heading.anchor, heading.anchorFallback, heading.destination})
            if (!name.isEmpty()) reserved.insert(name);
        // The ordinary legacy label route is also an actual destination.
        if (!heading.title.isEmpty()) {
            reserved.insert(heading.title);
            auto underscored = heading.title; underscored.replace(QChar(' '), QChar('_'));
            reserved.insert(underscored);
        }
    }
    // Only the default census supplies legacy label aliases used by jumpToFragment.
    // Expanded paths reserve actual rendered positions, never invented label routes.
    for (const auto &heading : headingDestinations(entry, true))
        if (!heading.destination.isEmpty()) reserved.insert(heading.destination);
    const auto sections = entry.value("sections").toArray();
    for (qsizetype i = 0; i < sections.size(); ++i) {
        reserved.insert(QStringLiteral("section-%1").arg(i));
        const auto blocks = sections[i].toObject().value("blocks").toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j) reserved.insert(QStringLiteral("block-%1-%2").arg(i).arg(j));
    }
    for (const auto &raw : entry.value("references").toArray())
        reserved.insert(QStringLiteral("reference-%1").arg(raw.toObject().value("number").toInteger()));
    const auto references = CompiledReferences::validate(entry);
    for (auto it = references.citationSections.begin(); it != references.citationSections.end(); ++it) reserved.insert(it.key());
    for (auto it = references.referenceSections.begin(); it != references.referenceSections.end(); ++it) reserved.insert(it.key());
    return HeadingContentDestinations::validate(entry, reserved);
}

// Layout whitespace has no words, actions or formatting metadata. In a
// section-heading edge it duplicates the enclosing block boundary; in an
// ordinary depth-zero paragraph it must not manufacture another empty block.
// Explicit code/Poem/NBSP/bidi/media metadata never takes this display path.
bool ordinaryLayoutWhitespaceSpan(const QJsonObject &span, bool allowBreak) {
    if (SemanticHtml::present(span.value(QStringLiteral("image")))
        || SemanticHtml::present(span.value(QStringLiteral("ruby")))
        || SemanticHtml::present(span.value(QStringLiteral("inline_padding_group")))
        || SemanticHtml::present(span.value(QStringLiteral("inline_box_group")))
        || SemanticHtml::present(span.value(QStringLiteral("clipped_absolute")))
        || CompiledInlineAction::present(span)) return false;
    if (SemanticHtml::present(span.value(QStringLiteral("tooltip")))) return false;
    if (SemanticHtml::present(span.value(QStringLiteral("inline_style"))) || SemanticHtml::present(span.value(QStringLiteral("font_family")))) return false;
    const QString kind = span.value(QStringLiteral("kind")).toString();
    if (kind != QStringLiteral("text") && !(allowBreak && kind == QStringLiteral("line_break"))) return false;
    for (const QString &key : {QStringLiteral("target"), QStringLiteral("trail"), QStringLiteral("language"),
         QStringLiteral("classes"), QStringLiteral("direction"), QStringLiteral("explanation")})
        if (!span.value(key).toString().isEmpty()) return false;
    const QJsonValue scale = span.value(QStringLiteral("font_scale"));
    if (!scale.isUndefined() && !scale.isNull() && (scale.toDouble(1) != 1
        || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("normal_body")
            || span.value(QStringLiteral("font_scale_basis")).toString() == QStringLiteral("css_px"))) return false;
    const QString role = span.value(QStringLiteral("role")).toString();
    if (!role.isEmpty() && role != QStringLiteral("normal")) return false;
    if (!span.value(QStringLiteral("foreground")).toString().isEmpty() ||
        !span.value(QStringLiteral("background")).toString().isEmpty()) return false;
    for (const QString &key : {QStringLiteral("bold"), QStringLiteral("italic"), QStringLiteral("code"),
         QStringLiteral("small"), QStringLiteral("superscript"), QStringLiteral("subscript"),
         QStringLiteral("strike"), QStringLiteral("underline")})
        if (span.value(key).toBool()) return false;
    for (const QChar c : span.value(QStringLiteral("text")).toString())
        if (c != QChar(' ') && c != QChar('\t') && c != QChar('\r') && c != QChar('\n')) return false;
    return true;
}
QJsonArray compactSectionHeadingDisplaySpans(QJsonArray spans, bool validatedContentDestination = false) {
    if (validatedContentDestination) {
        // The declared owner was validated before rendering. Drop its one
        // structural terminator from this display copy, even with font_family.
        CompiledContent::require(!spans.isEmpty());
        const auto last = spans.last().toObject();
        CompiledContent::require(last.value("kind") == QStringLiteral("line_break")
            && last.value("text") == QStringLiteral("\n")
            && last.value("trail").toString().isEmpty());
        spans.removeLast();
        return spans;
    }
    if (SemanticHtml::hasInlineFamily(spans)) return spans;
    qsizetype start = 0, end = spans.size();
    while (start < end && ordinaryLayoutWhitespaceSpan(spans[start].toObject(), true)) ++start;
    while (end > start && ordinaryLayoutWhitespaceSpan(spans[end - 1].toObject(), true)) --end;
    QJsonArray display;
    for (qsizetype i = start; i < end; ++i) display.append(spans[i]);
    return display;
}


}
namespace Prior91 {
using After::HeadingDestination;
using After::sectionHeadingSpans;
using After::referenceBlocks;
using After::referenceBlockLocation;
QVector<HeadingDestination> headingDestinations(const QJsonObject &entry, bool renderedNames = false) {
    QVector<HeadingDestination> result;
    const auto visitBlock = [&](auto &&visit, const QJsonObject &block, const QString &location, int rootBlock, bool cellLocal, int tableDepth, int sectionIndex, int contentDepth = 0) -> void {
        // The reserved-name census follows the same locations as blockHtml.
        // Keep the legacy navigation/menu traversal unchanged.
        if (renderedNames) {
            if (CompiledContent::present(block.value("description_body"))) {
                visit(visit, DescriptionBody::box(block), location, rootBlock, cellLocal, tableDepth, sectionIndex, contentDepth);
                return;
            }
            if (block.value("kind") == QStringLiteral("container") || CompiledContent::present(block.value("container"))) {
                const auto owned = CompiledContent::containerBlock(block);
                const auto next = CompiledContent::Depth{contentDepth, tableDepth - 1}.nestedContent();
                const auto children = owned.value("blocks").toArray();
                for (qsizetype i = 0; i < children.size(); ++i)
                    visit(visit, children[i].toObject(), location + QStringLiteral("/container/%1").arg(i),
                        rootBlock, cellLocal, tableDepth, sectionIndex, next.content);
                return;
            }
            const auto figure = [&](const QJsonObject &owner, int depth) {
                if (!CompiledContent::present(owner.value("caption_blocks"))) return;
                const auto next = CompiledContent::Depth{depth, tableDepth - 1}.nestedContent();
                for (const auto &child : owner.value("caption_blocks").toArray())
                    visit(visit, child.toObject(), {}, rootBlock, cellLocal, tableDepth, sectionIndex, next.content);
            };
            const auto parts = [&](auto &&self, const QJsonArray &values, int depth) -> void {
                for (const auto &raw : values) {
                    const auto part = raw.toObject();
                    if (part.value("kind") == QStringLiteral("figure")) figure(part.value("figure").toObject(), depth);
                    else if (part.value("kind") == QStringLiteral("scope")) {
                        const auto next = CompiledContent::Depth{depth, tableDepth - 1}.nestedContent();
                        self(self, part.value("scope").toObject().value("parts").toArray(), next.content);
                    }
                }
            };
            if (CompiledContent::present(block.value("flow"))) {
                const auto next = CompiledContent::Depth{contentDepth, tableDepth - 1}.nestedContent();
                parts(parts, block.value("flow").toArray(), next.content);
            } else if (CompiledContent::present(block.value("figure"))) figure(block.value("figure").toObject(), contentDepth);
        }
        if (block.value(QStringLiteral("kind")).toString() == QStringLiteral("heading")) {
            QString label;
            for (const QJsonValue &value : block.value(QStringLiteral("spans")).toArray()) {
                const QJsonObject span = value.toObject();
                label += span.value(QStringLiteral("kind")).toString() == QStringLiteral("line_break") ? QStringLiteral("\n")
                    : span.value(QStringLiteral("text")).toString() + span.value(QStringLiteral("trail")).toString();
            }
            const QString anchor = block.value(QStringLiteral("anchor")).toString();
            const QString fallback = block.value(QStringLiteral("anchor_fallback")).toString();
            if (!label.isEmpty() || !anchor.isEmpty() || !fallback.isEmpty() || (renderedNames && !location.isEmpty()))
                result.append({label, anchor, fallback, sectionIndex, rootBlock, location, cellLocal});
        }
        const auto visitTable = [&](auto &&tables, const QJsonObject &table, const QString &tableLocation, int depth) -> void {
            if (depth > CompiledContent::maxTableDepth) throw DictApiError("nested table depth exceeds presentation limit");
            if (renderedNames && CompiledContent::present(table.value("caption_blocks"))) {
                const auto next = CompiledContent::Depth{contentDepth, depth - 1}.nestedContent();
                const auto disclosure = CompiledContent::tableCaptionDisclosure(table);
                const auto children = table.value("caption_blocks").toArray();
                for (qsizetype i = 0; i < children.size(); ++i) {
                    const auto childLocation = disclosure && !tableLocation.isEmpty()
                        ? tableLocation + QStringLiteral("/caption/%1").arg(i) : QString();
                    visit(visit, children[i].toObject(), childLocation, rootBlock, true, depth + 1, sectionIndex, next.content);
                }
            }
            const QJsonArray rows = table.value(QStringLiteral("rows")).toArray();
            for (qsizetype r = 0; r < rows.size(); ++r) {
                const QJsonArray cells = rows[r].toObject().value(QStringLiteral("cells")).toArray();
                for (qsizetype c = 0; c < cells.size(); ++c) {
                    const QJsonObject cell = cells[c].toObject();
                    const QString cellLocation = tableLocation + QStringLiteral("-row-%1-cell-%2").arg(r).arg(c);
                    const QJsonValue contents = cell.value(QStringLiteral("blocks"));
                    if (!contents.isUndefined() && !contents.isNull()) {
                        if (!contents.isArray() || !cell.value(QStringLiteral("spans")).toArray().isEmpty() ||
                            (!cell.value(QStringLiteral("nested_table")).isUndefined() && !cell.value(QStringLiteral("nested_table")).isNull()))
                            throw DictApiError("invalid ordered table cell");
                        const QJsonArray blocks = contents.toArray();
                        for (qsizetype n = 0; n < blocks.size(); ++n)
                            visit(visit, blocks[n].toObject(), cellLocation + QStringLiteral("-block-%1").arg(n), rootBlock, true, depth + 1, sectionIndex, contentDepth);
                    } else if (cell.value(QStringLiteral("nested_table")).isObject()) {
                        tables(tables, cell.value(QStringLiteral("nested_table")).toObject(), cellLocation + QStringLiteral("-table"), depth + 1);
                    }
                }
            }
        };
        if (block.value(QStringLiteral("table")).isObject())
            visitTable(visitTable, block.value(QStringLiteral("table")).toObject(), location, tableDepth);
    };
    const QJsonArray sections = entry.value(QStringLiteral("sections")).toArray();
    for (qsizetype i = 0; i < sections.size(); ++i) {
        const QJsonObject section = sections[i].toObject();
        const QString title = section.value(QStringLiteral("title")).toString();
        if (!title.isEmpty() || !section.value(QStringLiteral("anchor")).toString().isEmpty() || !section.value(QStringLiteral("anchor_fallback")).toString().isEmpty()) result.append({title, section.value(QStringLiteral("anchor")).toString(), section.value(QStringLiteral("anchor_fallback")).toString(), int(i)});
        const bool companion = !sectionHeadingSpans(section).isEmpty();
        const QJsonArray blocks = section.value(QStringLiteral("blocks")).toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j) {
            if (j == 0 && companion) continue;
            visitBlock(visitBlock, blocks[j].toObject(), QStringLiteral("block-%1-%2").arg(i).arg(j), int(j), false, 1, int(i));
        }
    }
    const QJsonArray references = entry.value(QStringLiteral("references")).toArray();
    for (qsizetype i = 0; i < references.size(); ++i) {
        const QJsonObject reference = references[i].toObject();
        const QJsonValue contents = referenceBlocks(reference);
        if (contents.isUndefined() || contents.isNull()) continue;
        const QJsonArray blocks = contents.toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j)
            visitBlock(visitBlock, blocks[j].toObject(), referenceBlockLocation(reference, i, j), int(j), true, 1, -1);
    }
    return result;
}

QMap<int, QString> headingContentDestinations(const QJsonObject &entry) {
    QSet<QString> reserved{QStringLiteral("wikidict-private-entry-body-begin/1"),
                           QStringLiteral("wikidict-private-entry-body-end/1")};
    for (const auto &heading : headingDestinations(entry, true)) {
        for (const auto &name : {heading.anchor, heading.anchorFallback, heading.destination})
            if (!name.isEmpty()) reserved.insert(name);
        // The ordinary legacy label route is also an actual destination.
        if (!heading.title.isEmpty()) {
            reserved.insert(heading.title);
            auto underscored = heading.title; underscored.replace(QChar(' '), QChar('_'));
            reserved.insert(underscored);
        }
    }
    const auto sections = entry.value("sections").toArray();
    for (qsizetype i = 0; i < sections.size(); ++i) {
        reserved.insert(QStringLiteral("section-%1").arg(i));
        const auto blocks = sections[i].toObject().value("blocks").toArray();
        for (qsizetype j = 0; j < blocks.size(); ++j) reserved.insert(QStringLiteral("block-%1-%2").arg(i).arg(j));
    }
    for (const auto &raw : entry.value("references").toArray())
        reserved.insert(QStringLiteral("reference-%1").arg(raw.toObject().value("number").toInteger()));
    const auto references = CompiledReferences::validate(entry);
    for (auto it = references.citationSections.begin(); it != references.citationSections.end(); ++it) reserved.insert(it.key());
    for (auto it = references.referenceSections.begin(); it != references.referenceSections.end(); ++it) reserved.insert(it.key());
    return HeadingContentDestinations::validate(entry, reserved);
}


}
    static QJsonObject styledHeadingEntry(Qt::LayoutDirection direction, bool floating = true) {
        const auto px = [](double value) { return QJsonObject{{"unit", "px"}, {"value", value}}; };
        const auto edges = [&](double top, double right, double bottom, double left) {
            return QJsonObject{{"top", px(top)}, {"right", px(right)}, {"bottom", px(bottom)}, {"left", px(left)}};
        };
        const auto text = [](const QString &value) { return QJsonObject{{"kind", "text"}, {"text", value}, {"trail", ""}}; };
        const auto paragraph = [&](const QString &value) {
            return QJsonObject{{"kind", "paragraph"}, {"depth", 0}, {"spans", QJsonArray{text(value)}},
                {"style", QJsonObject{{"margins", edges(0, 0, 0, 0)}}}};
        };
        const QJsonObject stack{{"names", QJsonArray{"Linux Libertine", "Georgia", "Times", "Source Serif 4"}}, {"fallback", "serif"}};
        const QJsonObject family{{"stack", stack}};
        const QJsonObject font{{"font_scale", 1.25}, {"font_scale_basis", "normal_body"},
            {"small", false}, {"superscript", false}, {"subscript", false}, {"font_normalized", false},
            {"bold", false}, {"italic", false}, {"code", false}, {"language", "th"}, {"classes", ""}, {"role", "normal"}, {"font_features", "normal"}};
        const QJsonObject box{{"margins", edges(7.25, 3.5, 5.5, 2.25)}, {"padding", edges(1.25, 2.5, 1.75, 3.25)},
            {"border", QJsonObject{{"solid", QJsonObject{{"width", px(0.5)}, {"color", QJsonObject{{"rgb", "#225588"}}}}}}},
            {"owner_font_scale", 1.25}, {"line_height", QJsonObject{{"multiplier", 1.4}}},
            {"font_family", family}, {"clear", "none"}, {"text_align", "left"}};
        const QString title = QStringLiteral("  Thai") + QChar(0x00a0) + QStringLiteral("  title  ");
        const QJsonArray spans{text(QStringLiteral("  ")), QJsonObject{{"kind", "link"}, {"text", "Thai"}, {"target", "dog"}, {"trail", ""}},
            text(QString(QChar(0x00a0)) + QStringLiteral("  title  "))};
        const QJsonObject companion{{"kind", "heading"}, {"depth", 0}, {"level", 2}, {"anchor", "typed-heading"},
            {"anchor_fallback", "typed-heading-fallback"}, {"spans", spans}};
        const QJsonObject heading{{"title", title}, {"level", 2}, {"anchor", "typed-heading"}, {"anchor_fallback", "typed-heading-fallback"},
            {"heading_style", QJsonObject{{"box", box}, {"font", font}, {"direction", direction == Qt::RightToLeft ? "rtl" : "ltr"}}},
            {"blocks", QJsonArray{companion, paragraph("AFTER HEADING")}}};
        QJsonArray prefix;
        if (floating) {
            const QJsonObject cell{{"spans", QJsonArray{}}, {"blocks", QJsonArray{paragraph(QStringLiteral("FLOAT\n").repeated(5))}}};
            const QJsonObject table{{"geometry", QJsonObject{{"width", px(70)}, {"border", 0}, {"cell_padding", 0}, {"cell_spacing", 0}}},
                {"style", QJsonObject{{"float_side", "left"}, {"margins", edges(0, 0, 0, 0)}}},
                {"rows", QJsonArray{QJsonObject{{"cells", QJsonArray{cell}}}}}};
            prefix.append(QJsonObject{{"kind", "table"}, {"table", table}});
        } else prefix.append(paragraph("REAL PREFIX BODY"));
        return QJsonObject{{"title", "Typed heading control"}, {"kind", "language"}, {"language", "English"}, {"language_code", "en"},
            {"body_adjoining", "ordinary"}, {"preamble_spans", QJsonArray{text("PREFIX OUTSIDE BODY")}},
            {"sections", QJsonArray{QJsonObject{{"title", ""}, {"level", 0}, {"anchor", ""}, {"anchor_fallback", ""}, {"blocks", prefix}}, heading}},
            {"references", QJsonArray{QJsonObject{{"kind", "fragment"}, {"spans", QJsonArray{text("METADATA NOTE")}}}}}, {"media", QJsonArray{}}};
    }



static unsigned checks = 0;
static void requireCheck(bool ok, const char *name) {
    ++checks;
    if (!ok) throw std::runtime_error(name);
}
template<class F> static bool rejected(F action) {
    try { action(); } catch (const std::runtime_error &) { return true; }
    return false;
}
static QJsonObject leaf(const QString &text, bool bold = false) {
    return {{"kind", "text"}, {"text", text}, {"trail", ""}, {"bold", bold}};
}
static QJsonObject owned(const QString &title, const QString &authored) {
    const QJsonObject block{{"kind", "heading"}, {"level", 2}, {"depth", 0},
        {"anchor", "Generated"}, {"anchor_fallback", "Generated_fallback"},
        {"spans", QJsonArray{leaf(authored), QJsonObject{{"kind", "line_break"}, {"text", "\n"}}}}};
    return {{"level", 2}, {"title", title}, {"anchor", "Generated"},
        {"anchor_fallback", "Generated_fallback"}, {"heading_content_destination", "toc"},
        {"blocks", QJsonArray{block}}};
}
static QJsonObject entryFor(const QJsonObject &section) {
    return {{"presentation_version", "DPRa"}, {"title", "Fixture"}, {"kind", "language"},
        {"language", "English"}, {"language_code", "en"}, {"display_title", QJsonArray{}},
        {"preamble_spans", QJsonArray{}}, {"references", QJsonArray{}},
        {"sections", QJsonArray{section}}, {"media", QJsonArray{}}};
}
static QJsonObject changeSpans(QJsonObject section, QJsonArray spans) {
    auto blocks=section.value("blocks").toArray(); auto b=blocks[0].toObject();
    b.insert("spans",spans);blocks[0]=b;section.insert("blocks",blocks);return section;
}
static QJsonObject wrappedSection(QJsonObject heading) {
    auto style=heading.value("heading_style").toObject();auto box=style.value("box").toObject();
    const QJsonObject zero{{"unit","px"},{"value",0}},none{{"none",QJsonObject{}}};
    const auto em=[](double n){return QJsonObject{{"unit","em"},{"value",n}};};
    const auto sides=[&](const QJsonObject &top){return QJsonObject{{"top",top},{"right",zero},{"bottom",zero},{"left",zero}};};
    box.insert("margins",sides(zero));box.insert("padding",sides(zero));
    box.insert("border",none);box.insert("positioning","relative_auto");
    const QJsonObject dash{{"dashed",QJsonObject{{"width",QJsonObject{{"unit","px"},{"value",1}}},
        {"color",QJsonObject{{"rgb","#a2a9b1"}}}}}};
    const QJsonObject outer{{"margins",sides(em(.4))},{"overflow","visible_x_clip_y"},
        {"border",QJsonObject{{"edges",QJsonObject{{"top",dash},{"right",none},{"bottom",none},{"left",none}}}}}};
    style.insert("wrappers",QJsonObject{{"outer",outer},
        {"inner",QJsonObject{{"padding",sides(em(1.25))}}},{"title_block_padding_right",em(3.2)}});
    style.insert("box",box);heading.insert("heading_style",style);heading.insert("level",3);
    auto blocks=heading.value("blocks").toArray();auto first=blocks[0].toObject();
    first.insert("level",3);blocks[0]=first;heading.insert("blocks",blocks);return heading;
}
int main(int argc,char **argv) {
  try {
    if(argc!=2) return 2;
    const QString root=QString::fromLocal8Bit(argv[1]);
    for(auto format:{QSettings::NativeFormat,QSettings::IniFormat})
        for(auto scope:{QSettings::UserScope,QSettings::SystemScope})
            QSettings::setPath(format,scope,root+"/config");
    QCoreApplication::setOrganizationName("WikidictTest");
    QCoreApplication::setApplicationName("HeadingBridge13");
    QSettings explicitSettings("WikidictTest","HeadingBridge13"),implicitSettings;
    requireCheck(explicitSettings.fileName().startsWith(root+"/"),"explicit settings");
    requireCheck(implicitSettings.fileName().startsWith(root+"/"),"implicit settings");
    QApplication app(argc,argv);
    struct Case {QString title,text;bool accepted,before;};
    const QString nbsp=QString(QChar(0xa0)),vt=QString(QChar(0xb)),ff=QString(QChar(0xc));
    const QList<Case> cases{
        {nbsp+"X"+nbsp,nbsp+"X"+nbsp,true,false},
        {"X"," \t"+nbsp+"X\r\n ",true,true},
        {"X  Y","X  Y",true,true},
        {"X Y","X  Y",false,false},
        {"X",vt+"X",false,false},
        {"X","X"+ff,false,false},
        {vt,vt,true,true},
        {" \t"," \t",true,false}
    };
    QJsonArray outcomes;
    for(qsizetype i=0;i<cases.size();++i) {
        const auto &c=cases[i];const auto section=owned(c.title,c.text);const auto entry=entryFor(section);
        const auto original=QJsonDocument(entry).toJson(QJsonDocument::Compact);
        bool accepted=false;
        try {accepted=After::headingContentDestinations(entry).value(0)=="toc";} catch(const std::runtime_error &){}
        requireCheck(accepted==c.accepted,"typed destination acceptance");
        const auto old=Before::sectionHeadingSpans(section),now=After::sectionHeadingSpans(section);
        requireCheck(!old.isEmpty()==c.before,"old companion counter");
        requireCheck(!now.isEmpty()==c.accepted,"new companion predicate");
        if(c.accepted) {
            requireCheck(now==section.value("blocks").toArray()[0].toObject().value("spans").toArray(),"authored spans unchanged");
            requireCheck(now.last().toObject().value("text")=="\n","structural LF retained");
            auto expectedDisplay=section.value("blocks").toArray()[0].toObject().value("spans").toArray();
            expectedDisplay.removeLast();
            requireCheck(After::compactSectionHeadingDisplaySpans(now,true)==expectedDisplay,"accepted owner removes only structural LF");
            requireCheck(now==section.value("blocks").toArray()[0].toObject().value("spans").toArray(),"accepted display input unchanged");
        }
        requireCheck(QJsonDocument(entry).toJson(QJsonDocument::Compact)==original,"entry unchanged");
        outcomes.append(QJsonObject{{"case",int(i)},{"accepted",accepted},{"before",!old.isEmpty()},{"after",!now.isEmpty()}});
    }
    auto section=owned("X","X");auto spans=section.value("blocks").toArray()[0].toObject().value("spans").toArray();
    auto badBreak=spans.last().toObject();badBreak.insert("text","");spans[spans.size()-1]=badBreak;
    requireCheck(spans.last().toObject().value("text")==QStringLiteral(""),"malformed LF fixture changed");
    const auto bad=entryFor(changeSpans(section,spans));
    requireCheck(rejected([&]{After::headingContentDestinations(bad);}),"noncanonical terminal LF refusal");
    requireCheck(After::sectionHeadingSpans(bad.value("sections").toArray()[0].toObject()).isEmpty(),"companion terminal LF refusal");
    requireCheck(rejected([&]{After::compactSectionHeadingDisplaySpans(spans,true);}),"display terminal LF refusal");
    auto duplicate=entryFor(section);duplicate.insert("sections",QJsonArray{section,section});
    requireCheck(rejected([&]{After::headingContentDestinations(duplicate);}),"duplicate owner");
    auto collision=section;collision.insert("heading_content_destination","Generated");
    requireCheck(rejected([&]{After::headingContentDestinations(entryFor(collision));}),"generated anchor collision");
    auto absent=section;absent.remove("heading_content_destination");
    requireCheck(After::headingContentDestinations(entryFor(absent)).isEmpty(),"absent sibling not synthesized");
    auto nested=section;auto blocks=nested.value("blocks").toArray();auto block=blocks[0].toObject();
    block.insert("heading_content_destination","nested");blocks[0]=block;nested.insert("blocks",blocks);
    requireCheck(rejected([&]{After::headingContentDestinations(entryFor(nested));}),"nested owner refusal");
    for(bool bold:{false,true}) {
        auto legacy=owned("X"," X ");legacy.remove("heading_content_destination");
        legacy=changeSpans(legacy,QJsonArray{leaf(" X ",bold),QJsonObject{{"kind","line_break"},{"text","\n"}}});
        const auto before=Before::sectionHeadingSpans(legacy),after=After::sectionHeadingSpans(legacy);
        requireCheck(before==after,"legacy companion equality");
        requireCheck(!after.isEmpty()==bold,"legacy richness guard");
    }

    unsigned routeCases=0;
    const auto nestedEntry=[&](const QString &id, bool legacyTable, bool emptyHeading) {
        auto owner=owned("X","X");owner.insert("heading_content_destination",id);
        QJsonObject h{{"kind","heading"},{"level",3},{"depth",0},
            {"spans",QJsonArray{leaf(emptyHeading?QString():QString("Nested heading"))}}};
        QJsonObject table{{"caption",QJsonArray{}},{"rows",QJsonArray{QJsonObject{{"cells",QJsonArray{
            QJsonObject{{"header",false},{"rowspan",1},{"colspan",1},{"spans",QJsonArray{}},{"blocks",QJsonArray{h}}}
        }}}}}};
        if(legacyTable) table=QJsonObject{{"caption",QJsonArray{}},{"rows",QJsonArray{QJsonObject{{"cells",QJsonArray{
            QJsonObject{{"header",false},{"rowspan",1},{"colspan",1},{"spans",QJsonArray{}},{"nested_table",table}}
        }}}}}};
        const QJsonObject tableBlock{{"kind","table"},{"spans",QJsonArray{}},{"table",table}};
        const QJsonObject container{{"kind","container"},{"spans",QJsonArray{}},
            {"container",QJsonObject{{"style",QJsonObject{}},{"blocks",QJsonArray{tableBlock}}}}};
        auto body=owner.value("blocks").toArray();body.append(container);owner.insert("blocks",body);
        return entryFor(owner);
    };
    const QString path="block-0-1/container/0-row-0-cell-0-block-0";
    for(bool legacyTable:{false,true}) for(bool emptyHeading:{false,true}) {
        const auto target=legacyTable?QString("block-0-1/container/0-row-0-cell-0-table-row-0-cell-0-block-0"):path;
        auto valid=nestedEntry(target+"/authored",legacyTable,emptyHeading);
        const auto bytes=QJsonDocument(valid).toJson(QJsonDocument::Compact);
        requireCheck(After::headingContentDestinations(valid).value(0)==target+"/authored","valid slash ID retained");
        requireCheck(QJsonDocument(valid).toJson(QJsonDocument::Compact)==bytes,"route fixture unchanged");
        auto collision=nestedEntry(target,legacyTable,emptyHeading);
        requireCheck(Before::headingContentDestinations(collision).value(0)==target,"old generated-path omission");
        requireCheck(rejected([&]{After::headingContentDestinations(collision);}),"exact rendered path collision refused");
        const auto before=Before::headingDestinations(valid);
        const auto after=After::headingDestinations(valid);
        requireCheck(before.size()==after.size(),"legacy heading menu count unchanged");
        for(qsizetype i=0;i<before.size();++i)
            requireCheck(before[i].title==after[i].title&&before[i].destination==after[i].destination
                &&before[i].anchor==after[i].anchor&&before[i].anchorFallback==after[i].anchorFallback,
                "legacy heading menu routes unchanged");
        ++routeCases;
    }


    unsigned captionCases=0;
    const auto captionEntry=[&](const QString &id, bool figureOwner, bool nestedTable, bool wrappedCaption) {
        auto owner=owned("X","X");owner.insert("heading_content_destination",id);
        const QJsonObject h{{"kind","heading"},{"level",3},{"depth",0},
            {"spans",QJsonArray{leaf("captionOnlyTitle")}}};
        const auto tableWith=[](const QJsonObject &cell) {
            return QJsonObject{{"caption",QJsonArray{}},{"rows",QJsonArray{QJsonObject{{"cells",QJsonArray{cell}}}}}};
        };
        QJsonObject inner=tableWith(QJsonObject{{"header",false},{"rowspan",1},{"colspan",1},
            {"spans",QJsonArray{}},{"blocks",QJsonArray{h}}});
        if(nestedTable) inner=tableWith(QJsonObject{{"header",false},{"rowspan",1},{"colspan",1},
            {"spans",QJsonArray{}},{"nested_table",inner}});
        QJsonObject captionBlock{{"kind","table"},{"spans",QJsonArray{}},{"table",inner}};
        if(wrappedCaption) captionBlock=QJsonObject{{"kind","container"},{"spans",QJsonArray{}},
            {"container",QJsonObject{{"style",QJsonObject{}},{"blocks",QJsonArray{captionBlock}}}}};
        QJsonObject outer;
        if(figureOwner) {
            outer=QJsonObject{{"kind","paragraph"},{"spans",QJsonArray{}},
                {"figure",QJsonObject{{"caption",QJsonArray{}},{"caption_blocks",QJsonArray{captionBlock}}}}};
        } else {
            auto table=tableWith(QJsonObject{{"header",false},{"rowspan",1},{"colspan",1},
                {"spans",QJsonArray{leaf("Body")}}});
            table.insert("caption_blocks",QJsonArray{captionBlock});
            outer=QJsonObject{{"kind","table"},{"spans",QJsonArray{}},{"table",table}};
        }
        auto blocks=owner.value("blocks").toArray();blocks.append(outer);owner.insert("blocks",blocks);
        return entryFor(owner);
    };
    for(bool figureOwner:{false,true}) for(bool nestedTable:{false,true}) {
        const QString invented=nestedTable?QString("-row-0-cell-0-table-row-0-cell-0-block-0"):
            QString("-row-0-cell-0-block-0");
        for(const auto &id:{invented,QString("captionOnlyTitle")}) {
            const auto e=captionEntry(id,figureOwner,nestedTable,false);
            const auto bytes=QJsonDocument(e).toJson(QJsonDocument::Compact);
            requireCheck(rejected([&]{Prior91::headingContentDestinations(e);}),"91df caption false reservation reproduced");
            requireCheck(After::headingContentDestinations(e).value(0)==id,"empty caption path and label ID accepted");
            requireCheck(QJsonDocument(e).toJson(QJsonDocument::Compact)==bytes,"caption source unchanged");
        }
        const QString actual="/container/0"+invented;
        const auto collision=captionEntry(actual,figureOwner,nestedTable,true);
        requireCheck(rejected([&]{After::headingContentDestinations(collision);}),"real caption container path collision refused");
        const auto distinct=captionEntry(actual+"/authored",figureOwner,nestedTable,true);
        requireCheck(After::headingContentDestinations(distinct).value(0)==actual+"/authored","noncolliding caption slash ID accepted");
        ++captionCases;
    }

    unsigned styles=0;
    for(auto direction:{Qt::LeftToRight,Qt::RightToLeft}) {
        auto e=styledHeadingEntry(direction,false);
        auto heading=e.value("sections").toArray()[1].toObject();
        for(bool wrapped:{false,true}) {
            const auto item=wrapped?wrappedSection(heading):heading;
            const auto original=QJsonDocument(item).toJson(QJsonDocument::Compact);
            const auto before=Before::sectionHeadingSpans(item),after=After::sectionHeadingSpans(item);
            requireCheck(!after.isEmpty()&&before==after,"heading_style companion preserved");
            requireCheck(after==item.value("blocks").toArray()[0].toObject().value("spans").toArray(),"heading_style authored bytes");
            requireCheck(After::headingContentDestinations(entryFor(item)).isEmpty(),"heading_style no content ID");
            requireCheck(QJsonDocument(item).toJson(QJsonDocument::Compact)==original,"heading_style immutable");
            auto wrong=item;auto style=wrong.value("heading_style").toObject();style.insert("direction","bad");wrong.insert("heading_style",style);
            requireCheck(rejected([&]{Before::sectionHeadingSpans(wrong);})&&rejected([&]{After::sectionHeadingSpans(wrong);}),"heading_style guard retained");
            auto both=item;both.insert("heading_content_destination","toc");
            requireCheck(rejected([&]{After::headingContentDestinations(entryFor(both));}),"exclusive heading styles");
            ++styles;
        }
    }

    // A validated full-content owner retains every authored run before its one structural LF.
    for(bool withFamily:{false,true}) for(bool whitespaceOnly:{false,true}) {
        const QString title=whitespaceOnly?QString(" \t"):QString("X");
        QJsonArray originalSpans=whitespaceOnly
            ?QJsonArray{leaf(" "),leaf("\t")}
            :QJsonArray{leaf(" \t"),leaf("X"),leaf("\r\n ")};
        if(withFamily) {
            const qsizetype at=whitespaceOnly?0:1;
            auto styled=originalSpans[at].toObject();
            styled.insert("font_family",QJsonObject{{"stack",QJsonObject{{"names",QJsonArray{"DejaVu Sans"}},{"fallback","serif"}}}});
            originalSpans[at]=styled;
        }
        originalSpans.append(QJsonObject{{"kind","line_break"},{"text","\n"}});
        const auto originalArrayBytes=QJsonDocument(originalSpans).toJson(QJsonDocument::Compact);
        const auto owner=changeSpans(owned(title,title),originalSpans);
        const auto ownerEntry=entryFor(owner);
        const auto originalEntryBytes=QJsonDocument(ownerEntry).toJson(QJsonDocument::Compact);
        requireCheck(After::headingContentDestinations(ownerEntry).value(0)=="toc","edge-space owner accepted");
        const auto source=After::sectionHeadingSpans(owner);
        auto expected=originalSpans;expected.removeLast();
        requireCheck(After::compactSectionHeadingDisplaySpans(source,true)==expected,"owner display preserves exact authored edge runs");
        requireCheck(source==originalSpans,"owner display input array unchanged");
        requireCheck(After::compactSectionHeadingDisplaySpans(source)==Before::compactSectionHeadingDisplaySpans(source),
            "non-owner legacy edge compaction unchanged");
        requireCheck(QJsonDocument(originalSpans).toJson(QJsonDocument::Compact)==originalArrayBytes,"original edge array unchanged");
        requireCheck(QJsonDocument(ownerEntry).toJson(QJsonDocument::Compact)==originalEntryBytes,"edge owner entry unchanged");
    }

    auto familySection=owned("X","X");
    auto familySpans=familySection.value("blocks").toArray()[0].toObject().value("spans").toArray();
    auto familyText=familySpans[0].toObject();
    familyText.insert("font_family",QJsonObject{{"stack",QJsonObject{{"names",QJsonArray{"DejaVu Sans"}},{"fallback","serif"}}}});
    familySpans[0]=familyText;familySection=changeSpans(familySection,familySpans);
    const auto familyEntry=entryFor(familySection);
    const auto familyBytes=QJsonDocument(familyEntry).toJson(QJsonDocument::Compact);
    requireCheck(After::headingContentDestinations(familyEntry).value(0)=="toc","font-family heading valid");
    const auto familySource=After::sectionHeadingSpans(familySection);
    const auto oldDisplay=Before::compactSectionHeadingDisplaySpans(familySource);
    const auto newDisplay=After::compactSectionHeadingDisplaySpans(familySource,true);
    requireCheck(oldDisplay==familySource&&oldDisplay.size()==2,"old font-family LF survives");
    requireCheck(newDisplay==QJsonArray{familyText},"remove only structural final LF");
    requireCheck(After::compactSectionHeadingDisplaySpans(familySource)==oldDisplay,"legacy family compaction unchanged");
    requireCheck(QJsonDocument(familyEntry).toJson(QJsonDocument::Compact)==familyBytes,"font-family source JSON unchanged");
    // Qt layout micro-control for the exact production display projection.
    // Only this fixture's text and canonical break are mapped; not a full-client claim.
    const auto lineCount=[](const QJsonArray &display) {
        QString html="<p style='margin:0;font-family:DejaVu Sans'>";
        for(const auto &raw:display) {
            const auto span=raw.toObject();
            html+=span.value("kind")=="line_break"?QString("<br>"):
                (span.value("text").toString()+span.value("trail").toString()).toHtmlEscaped();
        }
        QTextDocument document;document.setDocumentMargin(0);document.setHtml(html+"</p>");
        document.setTextWidth(640);(void)document.documentLayout()->documentSize();
        int lines=0;
        for(auto block=document.begin();block.isValid();block=block.next()) lines+=block.layout()->lineCount();
        return lines;
    };
    const int beforeLines=lineCount(oldDisplay),afterLines=lineCount(newDisplay);
    requireCheck(beforeLines==2&&afterLines==1,"font-family structural LF single-line geometry");

    QFile maps("/proc/self/maps");requireCheck(maps.open(QIODevice::ReadOnly),"runtime maps");
    QFile out(root+"/runtime-maps.txt");requireCheck(out.open(QIODevice::WriteOnly|QIODevice::NewOnly),"new maps output");
    const auto bytes=maps.readAll();requireCheck(bytes.size()<=256*1024&&out.write(bytes)==bytes.size()&&out.flush(),"maps complete");
    const auto result=QJsonDocument(QJsonObject{{"passed",true},{"checks",int(checks)},{"counter_cases",outcomes},
        {"heading_style_controls",int(styles)},{"generated_path_controls",int(routeCases)},{"caption_empty_path_controls",int(captionCases)},
        {"font_family_lines_before",beforeLines},{"font_family_lines_after",afterLines},{"whole_client",false}}).toJson(QJsonDocument::Compact);
    std::printf("%s\n",result.constData());
    return 0;
  } catch(const std::exception &e) {std::fprintf(stderr,"FAIL checks=%u %s\n",checks,e.what());return 1;}
}
