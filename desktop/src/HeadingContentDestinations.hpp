#pragma once
#include "CompiledContent.hpp"
#include <QMap>
#include <QSet>
#include <QVector>

namespace HeadingContentDestinations {
inline bool titleMatches(const QString &text, const QString &title) {
    if (text == title) return true;
    const auto edge = [](QChar c) {
        const auto u = c.unicode();
        return u == 0x09 || u == 0x0a || u == 0x0d || u == 0x20 || u == 0x00a0;
    };
    qsizetype first = 0, last = text.size();
    while (first < last && edge(text[first])) ++first;
    while (last > first && edge(text[last - 1])) --last;
    return QStringView(text).mid(first, last - first) == QStringView(title);
}
inline QMap<int, QString> validate(const QJsonObject &entry, QSet<QString> reserved) {
    using CompiledContent::present;
    using CompiledContent::require;
    const auto sections = entry.value("sections").toArray();
    bool any = false;
    for (const auto &raw : sections) any |= raw.toObject().contains("heading_content_destination");
    // Also reject misplaced new owners, even if no section declares one.
    struct Node { QJsonValue value; int depth; bool section; };
    QVector<Node> pending{{entry, 0, false}};
    qsizetype visited = 0;
    while (!pending.isEmpty()) {
        const auto node = pending.takeLast();
        require(++visited <= (1 << 22) && node.depth <= 256);
        if (node.value.isArray()) {
            for (const auto &child : node.value.toArray()) pending.append({child, node.depth + 1, false});
        } else if (node.value.isObject()) {
            const auto object = node.value.toObject();
            require(!object.contains("heading_content_destination") || node.section);
            for (const auto key : {"anchor", "anchor_fallback"})
                if (present(object.value(key))) {
                    require(object.value(key).isString());
                    if (!object.value(key).toString().isEmpty()) reserved.insert(object.value(key).toString());
                }
            if (present(object.value("inline_destinations"))) {
                require(object.value("inline_destinations").isArray());
                for (const auto &value : object.value("inline_destinations").toArray()) {
                    require(value.isObject() && value.toObject().value("id").isString());
                    reserved.insert(value.toObject().value("id").toString());
                }
            }
            for (auto it = object.begin(); it != object.end(); ++it) {
                if (node.depth == 0 && it.key() == "sections") {
                    require(it->isArray());
                    for (const auto &section : it->toArray()) {
                        require(section.isObject());
                        pending.append({section, node.depth + 1, true});
                    }
                } else if (it->isArray() || it->isObject()) pending.append({*it, node.depth + 1, false});
            }
        }
    }
    QMap<int, QString> result;
    if (!any) return result;
    const auto version = entry.value("presentation_version");
    require(!present(version) || version == QStringLiteral("DPRa"));
    QSet<QString> fresh;
    for (qsizetype i = 0; i < sections.size(); ++i) {
        const auto section = sections[i].toObject();
        if (!section.contains("heading_content_destination")) continue;
        const auto value = section.value("heading_content_destination");
        require(value.isString());
        const auto id = value.toString();
        require(!id.isEmpty() && id.toUtf8().size() <= 255);
        for (qsizetype j = 0; j < id.size(); ++j) {
            const auto c = id[j];
            require(c.unicode() > 0x20 && c.unicode() != 0x7f);
            if (c.isHighSurrogate()) { require(j + 1 < id.size() && id[++j].isLowSurrogate()); }
            else require(!c.isLowSurrogate());
        }
        require(!reserved.contains(id) && !fresh.contains(id));
        const auto level = section.value("level");
        require(level.isDouble() && level.toDouble() >= 1 && level.toDouble() <= 6
            && std::floor(level.toDouble()) == level.toDouble());
        require(!present(section.value("heading_style")) && section.value("title").isString()
            && !section.value("title").toString().isEmpty() && section.value("blocks").isArray());
        const auto blocks = section.value("blocks").toArray(); require(!blocks.isEmpty() && blocks.first().isObject());
        const auto block = blocks.first().toObject();
        require(block.value("kind") == QStringLiteral("heading") && block.value("level") == level);
        const auto depth = block.value("depth");
        require(!present(depth) || (depth.isDouble() && depth.toDouble() == 0));
        for (const auto key : {"path", "list_path", "number"})
            require(!present(block.value(key)) || (block.value(key).isString() && block.value(key).toString().isEmpty()));
        for (const auto key : {"anchor", "anchor_fallback"})
            require(block.value(key).toString() == section.value(key).toString());
        require(!present(block.value("inline_destinations"))
            || (block.value("inline_destinations").isArray() && block.value("inline_destinations").toArray().isEmpty()));
        for (const auto key : {"feature", "table", "figure", "flow", "container", "description_body",
                              "rule_style", "column_break_inside", "style", "text_align"})
            require(!present(block.value(key)));
        require(block.value("spans").isArray());
        const auto spans = block.value("spans").toArray(); require(spans.size() >= 2);
        QString text;
        for (qsizetype n = 0; n < spans.size(); ++n) {
            require(spans[n].isObject()); const auto span = spans[n].toObject();
            if (present(span.value("image"))) {
                const auto image = span.value("image").toObject();
                const auto file = image.value("file").toString();
                require(span.value("kind") == QStringLiteral("link") && !file.isEmpty()
                    && span.value("target").toString() == QStringLiteral("File:") + file
                    && span.value("text").toString().isEmpty() && span.value("trail").toString().isEmpty()
                    && !present(image.value("map")) && !present(image.value("static_poster"))
                    && !present(image.value("occurrence_layout")));
            }
            for (const auto key : {"ruby", "inline_padding_group", "inline_action_group",
                                  "inline_box_group", "audio_control", "clipped_absolute", "inline_style"})
                require(!present(span.value(key)));
            if (n + 1 == spans.size()) {
                require(span.value("kind") == QStringLiteral("line_break") && span.value("text") == QStringLiteral("\n"));
                for (const auto key : {"target", "trail", "classes", "language", "direction"})
                    require(!present(span.value(key)) || (span.value(key).isString() && span.value(key).toString().isEmpty()));
                for (const auto key : {"bold", "italic", "code", "small", "superscript", "subscript", "strike", "underline"})
                    require(!span.contains(key) || (span.value(key).isBool() && !span.value(key).toBool()));
                for (const auto key : {"font_scale", "font_family", "font_features"})
                    require(!present(span.value(key)));
            } else {
                require(span.value("kind") == QStringLiteral("text") || span.value("kind") == QStringLiteral("link")
                    || span.value("kind") == QStringLiteral("external_link"));
                require(span.value("text").isString());
                require(!present(span.value("trail")) || span.value("trail").isString());
                text += span.value("text").toString() + span.value("trail").toString();
            }
        }
        require(titleMatches(text, section.value("title").toString()));
        result.insert(int(i), id); fresh.insert(id);
    }
    return result;
}
}
