#pragma once

#include <QColor>
#include <QJsonArray>
#include <QJsonObject>
#include <QMarginsF>
#include <QPointF>
#include <QStringList>
#include <cmath>
#include <limits>
#include <stdexcept>

// JSON semantic reader only. DPRc dispatch/census belongs to the shared reader.
// This domain is one ordinary box and one independently actionable Phonos child.
namespace CompiledBoxAudio {
inline bool present(const QJsonValue &v) { return !v.isNull() && !v.isUndefined(); }
inline void need(bool ok) { if (!ok) throw std::runtime_error("unsupported compiled box audio owner"); }
inline void keys(const QJsonObject &v, const QStringList &required, const QStringList &optional = {}) {
    for (const auto &key : required) need(v.contains(key));
    for (auto it = v.begin(); it != v.end(); ++it) need(required.contains(it.key()) || optional.contains(it.key()));
}
inline qreal number(const QJsonValue &v) {
    need(v.isDouble() && std::isfinite(v.toDouble())
        && std::abs(v.toDouble()) <= std::numeric_limits<float>::max());
    return v.toDouble();
}
inline QColor rgb(const QJsonValue &v) {
    need(v.isString()); const auto s = v.toString();
    need(s.size() == 7 && s.front() == '#');
    for (auto c : s.mid(1)) need((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'));
    return QColor(s);
}
inline qreal pixels(const QJsonValue &raw) {
    need(raw.isObject()); const auto v = raw.toObject(); keys(v, {"unit", "value"});
    need(v.value("unit") == "px"); const auto n = number(v.value("value")); need(n >= 0); return n;
}
inline bool requested(const QJsonObject &source) {
    const auto raw = source.value("inline_box_group");
    if (!raw.isObject()) return false;
    const auto group = raw.toObject();
    // A shadow is legal only in this domain. Invalid child counts must reach
    // read(), not fall back to the legacy inline-box renderer.
    if (present(group.value("shadow"))) return true;
    for (const auto &v : group.value("spans").toArray())
        if (v.isObject() && present(v.toObject().value("audio_control"))) return true;
    return false;
}
struct Source {
    QJsonObject owner, child;
    QMarginsF padding;
    QColor background, border, shadowColor;
    qreal borderWidth = 0, radius = 0, blur = 0, spread = 0, alpha = 0;
    QPointF shadowOffset;
    bool hasShadow = false;
};
inline void plainTraits(const QJsonObject &span, bool owner) {
    QStringList required{"kind", "text", "target", "trail", "language", "classes", "direction", "explanation",
                         "tooltip", "foreground", "background", "font_scale", "font_scale_basis", "bold", "italic",
                         "code", "small", "superscript", "subscript", "strike", "underline", "role"};
    required.append(owner ? QStringLiteral("inline_box_group") : QStringLiteral("audio_control"));
    keys(span, required);
    // This initial native domain has no additional text/style owner to flatten.
    for (const auto key : {"image", "ruby", "inline_action_group", "inline_padding_group", "link_paint",
                           "citation_marker", "inline_style", "inline_box", "audio", "clipped_absolute",
                           "font_family", "font_size", "text_align", "target_fragment"})
        need(!present(span.value(key)));
    if (!owner) need(!present(span.value("inline_box_group")));
    else need(!present(span.value("audio_control")));
    for (const auto key : {"bold", "italic", "code", "small", "superscript", "subscript", "strike", "underline"})
        need(span.value(key).isBool() && !span.value(key).toBool());
    need(span.value("role") == "normal" && span.value("direction") == "" && span.value("explanation") == "");
    need(span.value("text").isString() && span.value("trail") == "");
    need(span.value("font_scale_basis") == "normal_body" && number(span.value("font_scale")) > 0);
    need(!present(span.value("foreground")));
    if (owner) need(span.value("kind") == "text" && span.value("text") == ""
        && span.value("target") == "" && span.value("language") == "" && span.value("classes") == ""
        && !present(span.value("tooltip")));
}
inline Source read(const QJsonObject &source) {
    need(requested(source)); plainTraits(source, true);
    const auto raw = source.value("inline_box_group"); need(raw.isObject()); const auto group = raw.toObject();
    keys(group, {"padding", "border", "overlays", "spans"}, {"radius", "shadow", "atomic_layout"});
    need(!present(group.value("atomic_layout")) && group.value("overlays").isArray()
        && group.value("overlays").toArray().isEmpty() && group.value("spans").isArray());
    const auto children = group.value("spans").toArray(); need(children.size() == 1 && children.first().isObject());
    Source result; result.owner = source; result.child = children.first().toObject();
    const auto &child = result.child; plainTraits(child, false);
    need(child.value("kind") == "link" && child.value("text") == ""
        && child.value("target").isString() && child.value("target").toString().startsWith("File:")
        && child.value("target").toString().size() > 5 && child.value("language").isString()
        && !child.value("language").toString().isEmpty() && child.value("tooltip").isString()
        && !child.value("tooltip").toString().isEmpty());
    need(child.value("font_scale") == source.value("font_scale")
        && child.value("font_scale_basis") == source.value("font_scale_basis")
        && child.value("background") == source.value("background"));
    const auto file = child.value("target").toString().mid(5);
    const auto classes = child.value("classes"); need(classes.isString());
    const auto tokens = classes.toString().split(' ', Qt::SkipEmptyParts);
    const QStringList expected{"wikidict-media", "wikidict-media-file-" + QString::fromLatin1(file.toUtf8().toHex()),
                               "ext-phonos", "ext-phonos-PhonosButton"};
    need(tokens.size() == expected.size());
    for (const auto &token : expected) need(tokens.count(token) == 1);
    const auto controlRaw = child.value("audio_control"); need(controlRaw.isObject());
    const auto control = controlRaw.toObject(); keys(control, {"width", "height", "focus", "presentation"});
    need(control.value("presentation") == "phonos_button" && control.value("width").isNull()
        && control.value("height").isNull() && control.value("focus").isNull());
    result.background = rgb(source.value("background"));
    const auto paddingRaw = group.value("padding"); need(paddingRaw.isObject()); const auto padding = paddingRaw.toObject();
    keys(padding, {"top", "right", "bottom", "left"});
    result.padding = QMarginsF(pixels(padding.value("left")), pixels(padding.value("top")),
                              pixels(padding.value("right")), pixels(padding.value("bottom")));
    const auto borderRaw = group.value("border"); need(borderRaw.isObject()); const auto border = borderRaw.toObject();
    keys(border, {"top", "right", "bottom", "left"});
    need(border.value("top").isObject()); const auto edge = border.value("top").toObject();
    for (const auto side : {"right", "bottom", "left"}) need(border.value(side) == border.value("top"));
    if (edge.contains("none")) {
        keys(edge, {"none"}); need(edge.value("none").isObject() && edge.value("none").toObject().isEmpty());
        result.border = Qt::transparent;
    } else {
        keys(edge, {"solid"}); need(edge.value("solid").isObject()); const auto solid = edge.value("solid").toObject();
        keys(solid, {"width", "color"}); result.borderWidth = pixels(solid.value("width"));
        need(solid.value("color").isObject()); const auto color = solid.value("color").toObject(); keys(color, {"rgb"});
        result.border = rgb(color.value("rgb"));
    }
    if (present(group.value("radius"))) result.radius = pixels(group.value("radius"));
    if (present(group.value("shadow"))) {
        need(group.value("shadow").isObject()); const auto shadow = group.value("shadow").toObject();
        keys(shadow, {"offset_x", "offset_y", "blur", "spread", "color", "alpha"});
        result.hasShadow = true;
        result.shadowOffset = QPointF(number(shadow.value("offset_x")), number(shadow.value("offset_y")));
        result.blur = number(shadow.value("blur")); need(result.blur >= 0);
        result.spread = number(shadow.value("spread")); result.alpha = number(shadow.value("alpha"));
        need(result.alpha >= 0 && result.alpha <= 1); result.shadowColor = rgb(shadow.value("color"));
    }
    return result;
}
inline QJsonObject leaf(const QJsonObject &source) { return requested(source) ? read(source).child : source; }
} // namespace CompiledBoxAudio
