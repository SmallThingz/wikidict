#pragma once
#include "DictApi.hpp"
#include <QApplication>
#include <QFontMetricsF>
#include <QJsonArray>
#include <QJsonObject>
#include <QLineEdit>
#include <QPalette>
#include <QPointer>
#include <QPushButton>
#include <QRegularExpression>
#include <QStyle>
#include <QStyleOptionFrame>
#include <QToolTip>
#include <QUrl>
#include <QVBoxLayout>
#include <QtMath>
#include <functional>
#include <limits>

namespace CompiledInputBox {
inline bool present(const QJsonValue &value) { return !value.isNull() && !value.isUndefined(); }
inline void require(bool ok) { if (!ok) throw DictApiError("Invalid compiled page-creation control"); }
inline bool label(const QJsonValue &raw, bool allowEmpty) {
    if (!raw.isString()) return false;
    const auto value = raw.toString(); const auto bytes = value.toUtf8();
    if ((!allowEmpty && value.isEmpty()) || bytes.size() > 512 || QString::fromUtf8(bytes) != value) return false;
    for (const auto ch : value) if (ch.unicode() < 0x20 || ch.unicode() == 0x7f || ch == '<' || ch == '>') return false;
    return true;
}
inline QJsonObject validate(const QJsonObject &span, const QString &sourceHost = {}) {
    require(span.value("inputbox_create").isObject() && span.value("kind") == QJsonValue("text"));
    for (const auto key : {"text", "trail", "target", "explanation", "classes", "direction", "language"})
        require(!present(span.value(key)) || (span.value(key).isString() && span.value(key).toString().isEmpty()));
    require(!present(span.value("role")) || span.value("role") == QJsonValue("normal"));
    require(!present(span.value("font_scale_basis")) || span.value("font_scale_basis") == QJsonValue("context"));
    for (const auto key : {"target_fragment", "tooltip", "foreground", "background", "font_scale", "font_features",
            "font_family", "link_paint", "inline_style", "image", "ruby", "inline_padding_group", "inline_action_group",
            "inline_box_group", "audio_control", "clipped_absolute", "pending_container"}) require(!present(span.value(key)));
    for (const auto key : {"bold", "italic", "code", "small", "superscript", "subscript", "strike", "underline"})
        require(!present(span.value(key)) || (span.value(key).isBool() && !span.value(key).toBool()));
    const auto value = span.value("inputbox_create").toObject();
    for (auto it = value.begin(); it != value.end(); ++it)
        require(QStringList{"action_url", "button_label", "size_chars", "required", "direction", "title_label", "placeholder", "background"}.contains(it.key()));
    const auto action = value.value("action_url");
    const QRegularExpression script(QStringLiteral("\\Ahttps://[a-z0-9]+(?:-[a-z0-9]+)*\\.wiktionary\\.org/w/index\\.php\\z"));
    require(action.isString() && action.toString().toUtf8().size() <= 2048 && script.match(action.toString()).hasMatch());
    if (!sourceHost.isEmpty()) require(action.toString() == QStringLiteral("https://") + sourceHost + QStringLiteral("/w/index.php"));
    require(value.value("required").isBool() && label(value.value("button_label"), false));
    const auto size = value.value("size_chars");
    require(size.isDouble() && size.toDouble() >= 1 && size.toDouble() <= 256 && size.toDouble() == size.toInt());
    if (present(value.value("direction"))) require(value.value("direction").isString()
        && QStringList{"ltr", "rtl", "auto"}.contains(value.value("direction").toString()));
    if (present(value.value("title_label"))) require(label(value.value("title_label"), false));
    if (present(value.value("placeholder"))) require(label(value.value("placeholder"), true));
    if (present(value.value("background"))) require(value.value("background").isString()
        && QRegularExpression(QStringLiteral("\\A#[0-9a-fA-F]{6}\\z")).match(value.value("background").toString()).hasMatch());
    return value;
}
inline void validateTree(const QJsonValue &root, const QString &sourceHost = {}) {
    struct Node { QJsonValue value; bool nested; int depth; };
    QList<Node> pending{{root, false, 0}};
    qsizetype visited = 0;
    while (!pending.isEmpty()) {
        const auto node = pending.takeLast();
        require(++visited <= (1 << 20) && node.depth <= 256);
        if (node.value.isArray()) {
            const auto values = node.value.toArray();
            require(values.size() <= (1 << 20) - visited - pending.size());
            for (const auto &child : values) pending.append({child, node.nested, node.depth + 1});
        } else if (node.value.isObject()) {
            const auto object = node.value.toObject();
            if (present(object.value("inputbox_create"))) {
                require(!node.nested); validate(object, sourceHost);
            }
            for (auto it = object.begin(); it != object.end(); ++it) if (it->isObject() || it->isArray()) {
                const bool owner = QStringList{"ruby", "inline_padding_group", "inline_action_group",
                    "inline_box_group", "clipped_absolute"}.contains(it.key());
                require(pending.size() < (1 << 20) - visited);
                pending.append({*it, node.nested || owner, node.depth + 1});
            }
        }
    }
}
// HTML form-urlencoded component encoding. In particular, a literal '+' must
// not turn into a space, and entered '&title=', '#', '%' and '?' stay title data.
inline QByteArray formComponent(const QString &value) {
    QByteArray out; const auto bytes = value.toUtf8();
    static constexpr char hex[] = "0123456789ABCDEF";
    for (const unsigned char byte : bytes) {
        if ((byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') || (byte >= '0' && byte <= '9')
            || byte == '*' || byte == '-' || byte == '.' || byte == '_') out += char(byte);
        else if (byte == ' ') out += '+';
        else { out += '%'; out += hex[byte >> 4]; out += hex[byte & 15]; }
    }
    return out;
}
inline QUrl editUrl(const QJsonObject &control, const QString &title) {
    const auto encoded = control.value("action_url").toString().toLatin1() + "?action=edit&title=" + formComponent(title)
        + "&create=" + formComponent(control.value("button_label").toString());
    const auto url = QUrl::fromEncoded(encoded, QUrl::StrictMode);
    require(url.isValid() && url.scheme() == "https" && !url.hasFragment());
    return url;
}

class Form final : public QWidget {
public:
    const QJsonObject control;
    QLineEdit *title = nullptr;
    QPushButton *create = nullptr;
    std::function<void(const QString &)> submit;
    explicit Form(QJsonObject value, QWidget *parent) : QWidget(parent), control(std::move(value)) {
        setObjectName(QStringLiteral("compiledPageCreation"));
        auto *box = new QVBoxLayout(this); box->setContentsMargins(0, 0, 0, 0);
        title = new QLineEdit(this); title->setObjectName(QStringLiteral("compiledPageCreationTitle"));
        title->setMaxLength(std::numeric_limits<int>::max());
        title->setAccessibleName(control.value("title_label").toString(control.value("button_label").toString()));
        title->setProperty("sizeChars", control.value("size_chars").toInt());
        title->setProperty("required", control.value("required").toBool());
        if (present(control.value("placeholder"))) title->setPlaceholderText(control.value("placeholder").toString());
        const auto direction = control.value("direction").toString();
        if (!direction.isEmpty()) title->setLayoutDirection(direction == "rtl" ? Qt::RightToLeft
            : direction == "ltr" ? Qt::LeftToRight : Qt::LayoutDirectionAuto);
        auto buttonText = control.value("button_label").toString(); buttonText.replace('&', "&&");
        create = new QPushButton(buttonText, this);
        create->setObjectName(QStringLiteral("compiledPageCreationSubmit"));
        create->setAutoDefault(false); create->setDefault(false);
        create->setAccessibleName(control.value("button_label").toString());
        box->addWidget(title, 0, Qt::AlignHCenter); box->addWidget(create, 0, Qt::AlignHCenter);
        setFocusProxy(title); setFocusPolicy(Qt::StrongFocus); QWidget::setTabOrder(title, create);
        if (present(control.value("background"))) {
            auto colors = palette(); colors.setColor(QPalette::Window, QColor(control.value("background").toString()));
            setPalette(colors); setAutoFillBackground(true);
        }
        connect(title, &QLineEdit::textChanged, this, [this] {
            title->setProperty("valueMissing", false); title->setAccessibleDescription({}); title->setToolTip({});
        });
        const auto activate = [this] {
            const QPointer<Form> self(this);
            if (!isEnabled()) return;
            // HTML required checks the empty value, not trimmed whitespace.
            if (control.value("required").toBool() && title->text().isEmpty()) {
                const auto message = tr("Please fill out this field.");
                title->setProperty("valueMissing", true); title->setAccessibleDescription(message); title->setToolTip(message);
                title->setFocus(Qt::OtherFocusReason);
                if (self) QToolTip::showText(title->mapToGlobal(QPoint(0, title->height())), message, title);
                return;
            }
            const auto value = title->text(); const auto action = submit;
            if (action) action(value);
        };
        connect(title, &QLineEdit::returnPressed, this, activate);
        connect(create, &QPushButton::clicked, this, activate);
    }
    QSize allocate(int available) {
        ensurePolished(); title->ensurePolished(); create->ensurePolished();
        const QFontMetricsF metrics(title->font());
        QStyleOptionFrame option; option.initFrom(title);
        option.lineWidth = title->style()->pixelMetric(QStyle::PM_DefaultFrameWidth, &option, title);
        const auto margins = title->textMargins();
        const QSize contents(qCeil(metrics.horizontalAdvance(QChar('0')) * control.value("size_chars").toInt())
            + margins.left() + margins.right(), qCeil(metrics.height()) + margins.top() + margins.bottom());
        const int desired = qMax(1, title->style()->sizeFromContents(QStyle::CT_LineEdit, &option, contents, title).width());
        const int width = qMax(1, qMin(available, qMax(desired, create->sizeHint().width())));
        title->setFixedWidth(qMin(width, desired)); create->setMaximumWidth(width);
        layout()->setSpacing(qMax(1, qRound(metrics.height() / 2)));
        layout()->setSizeConstraint(QLayout::SetNoConstraint);
        return QSize(width, title->sizeHint().height() + layout()->spacing() + create->sizeHint().height());
    }
};
}
