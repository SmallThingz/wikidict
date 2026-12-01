#pragma once
#include "CompiledInputBox.hpp"
#include "LogicalFlow.hpp"
#include <QAbstractTextDocumentLayout>
#include <QImage>
#include <QJsonDocument>
#include <QKeyEvent>
#include <QMap>
#include <QPainterPath>
#include <QRegion>
#include <QScopeGuard>
#include <QSet>
#include <QTextBlock>
#include <QTextCursor>
#include <QTextDocument>
#include <QTextImageFormat>
#include <QTimer>
#include <algorithm>
#include <utility>

namespace CompiledInputBox {
// One compiled span owns one native form and one document allocation. The
// image is transparent, local layout data; it is never an online resource.
class Host final : public QObject {
public:
    static constexpr auto markerScheme = "wikidict-inputbox-marker";
    static constexpr auto resourceScheme = "wikidict-inputbox-allocation";
    static constexpr int OrdinalProperty = QTextFormat::UserProperty + 0x5a90;
    static constexpr int SourceProperty = QTextFormat::UserProperty + 0x5a91;
    static constexpr int GenerationProperty = QTextFormat::UserProperty + 0x5a92;
    struct Occurrence {
        int ordinal = -1, basePosition = -1;
        QJsonObject span;
        QTextCursor cursor;
        QPointer<Form> widget;
        QString resource, text;
        QSize size;
    };
    QList<Occurrence> occurrences;
    struct SavedValue { int ordinal; QJsonObject span; QString text; };
    QList<SavedValue> savedValues(const QJsonObject &entry, const QString &scope) const {
        QList<SavedValue> result;
        if (current() && entry == entry_ && scope == scope_) for (const auto &row : occurrences)
            if (row.widget) result.append({row.ordinal, row.span, row.widget->title->text()});
        return result;
    }
    std::function<void()> requestSync;
    std::function<void(int)> reveal;
    std::function<bool(bool)> navigate;
    std::function<void(const QUrl &)> requestNavigate;
    std::function<bool(const std::function<void()> &)> editFormats;

    Host(QTextDocument *document, QWidget *viewport)
        : QObject(document), document_(document), layout_(document->documentLayout()), viewport_(viewport) {
        connect(document, &QTextDocument::contentsChanged, this, [this] {
            if (!formatting_ && revision_ >= 0 && !current()) retire();
        });
        connect(document, &QTextDocument::documentLayoutChanged, this, [this] { retire(); });
    }
    ~Host() override { retire(); }
    static QString marker(int ordinal) {
        require(ordinal >= 0);
        // The form itself stacks title/button. Its one inline allocation keeps
        // the enclosing compiled paragraph/cell and sibling positions intact.
        return QStringLiteral("<img src=\"%1:%2\" />").arg(QLatin1String(markerScheme)).arg(ordinal);
    }
    bool attached(QTextDocument *document, QWidget *viewport) const {
        return document_ == document && viewport_ == viewport && layout_ && document && document->documentLayout() == layout_;
    }
    bool current() const {
        return document_ && viewport_ && layout_ && document_->documentLayout() == layout_
            && revision_ >= 0 && document_->revision() == revision_ && document_->characterCount() == count_;
    }
    bool empty() const { return occurrences.isEmpty(); }
    int allocatedWidth() const { return allocatedWidth_; }
    bool activate() {
        if (!current() || formatting_) return false;
        const QPointer<Host> self(this); const auto generation = generation_;
        interactive_ = true;
        for (const auto &row : QList<Occurrence>(occurrences)) {
            if (!row.widget) return false;
            row.widget->setEnabled(true);
            if (!self || generation_ != generation || !current()) return false;
        }
        return true;
    }
    bool ownsFocusWidget(const QWidget *widget) const {
        if (!widget || !current()) return false;
        for (const auto &row : occurrences) if (row.widget
            && (widget == row.widget || row.widget->isAncestorOf(widget))) return true;
        return false;
    }
    QList<QPair<int, QPointer<QWidget>>> focusTargets() const {
        QList<QPair<int, QPointer<QWidget>>> result;
        if (current()) for (const auto &row : occurrences) if (row.widget && row.widget->isVisible() && row.widget->isEnabled()) {
            result.append({row.cursor.position(), row.widget->title});
            result.append({row.cursor.position(), row.widget->create});
        }
        return result;
    }
    void retire() {
        const QPointer<Host> self(this);
        ++generation_; revision_ = -1; count_ = -1; heldRevision_ = -1;
        formatting_ = false; interactive_ = false; metricsQueued_ = false; semanticText_.clear(); entry_ = {}; scope_.clear();
        const auto old = std::exchange(occurrences, {});
        for (const auto &row : old) {
            if (row.widget) {
                row.widget->submit = {};
                row.widget->setEnabled(false); if (!self) return;
                if (row.widget) row.widget->hide(); if (!self) return;
                if (row.widget) row.widget->deleteLater();
            }
            if (document_) document_->addResource(QTextDocument::ImageResource, QUrl(row.resource), QVariant());
            if (!self) return;
        }
    }
    int availableWidth() const {
        if (!viewport_) return 1;
        // Reserve six reader ems at the viewport edge, as on the Web path.
        // Qt supplies actual font/device metrics; authored size_chars remains
        // a preferred title width rather than a minimum table-cell width.
        const auto font = viewport_->font();
        const qreal em = font.pixelSize() > 0 ? font.pixelSize() : font.pointSizeF() * viewport_->logicalDpiY() / 72;
        return qMax(1, viewport_->width() - qCeil(6 * qMax(qreal(1), em)));
    }
    void expand(const QMap<int, QJsonObject> &sources, const QString &sourceHost,
            const QJsonObject &entry, const QString &scope, const QList<SavedValue> &saved) {
        require(document_ && viewport_ && layout_ && document_->documentLayout() == layout_
            && !document_->isLayoutEnabled() && occurrences.isEmpty());
        const QPointer<Host> self(this); const auto generation = generation_;
        const auto same = [&] { return self && document_ && viewport_ && layout_ && generation_ == generation
            && document_->documentLayout() == layout_ && !document_->isLayoutEnabled(); };
        struct Marker { QTextCursor cursor; int ordinal; };
        QList<Marker> markers; QSet<int> seen;
        for (auto block = document_->begin(); block.isValid(); block = block.next())
            for (auto it = block.begin(); !it.atEnd(); ++it) {
                const auto fragment = it.fragment();
                if (!fragment.isValid() || !fragment.charFormat().isImageFormat()) continue;
                const QUrl url(fragment.charFormat().toImageFormat().name());
                if (url.scheme() != QLatin1String(markerScheme)) continue;
                bool ok = false; const int ordinal = url.path().toInt(&ok);
                require(ok && ordinal >= 0 && url.path() == QString::number(ordinal) && !url.hasQuery() && !url.hasFragment()
                    && sources.contains(ordinal) && !seen.contains(ordinal)
                    && fragment.length() == 1 && fragment.text() == QString(QChar::ObjectReplacementCharacter));
                seen.insert(ordinal);
                QTextCursor cursor(document_); cursor.setPosition(fragment.position());
                cursor.setPosition(fragment.position() + 1, QTextCursor::KeepAnchor);
                markers.append({cursor, ordinal});
            }
        require(seen.size() == sources.size());
        entry_ = entry; scope_ = scope;
        allocatedWidth_ = availableWidth();
        for (const auto &marker : markers) {
            require(same());
            Occurrence row; row.ordinal = marker.ordinal; row.span = sources.value(marker.ordinal);
            const auto control = validate(row.span, sourceHost); row.text = control.value("button_label").toString();
            row.widget = new Form(control, viewport_);
            bool retained = false;
            const auto discard = qScopeGuard([&] { if (!retained && row.widget) row.widget->deleteLater(); });
            row.widget->hide(); require(same() && row.widget);
            row.widget->setEnabled(false); require(same() && row.widget);
            for (const auto &value : saved) if (value.ordinal == row.ordinal && value.span == row.span) {
                row.widget->title->setText(value.text); require(same() && row.widget); break;
            }
            row.widget->setFont(marker.cursor.charFormat().font().resolve(document_->defaultFont()));
            row.size = row.widget->allocate(allocatedWidth_); require(same() && row.widget);
            row.resource = QStringLiteral("%1:%2/%3").arg(QLatin1String(resourceScheme)).arg(generation_).arg(row.ordinal);
            QImage transparent(1, 1, QImage::Format_ARGB32_Premultiplied); transparent.fill(Qt::transparent);
            document_->addResource(QTextDocument::ImageResource, QUrl(row.resource), transparent);
            require(same());
            auto format = marker.cursor.charFormat().toImageFormat();
            format.setName(row.resource); format.setWidth(row.size.width()); format.setHeight(row.size.height());
            format.setProperty(OrdinalProperty, row.ordinal);
            format.setProperty(SourceProperty, QJsonDocument(row.span).toJson(QJsonDocument::Compact));
            format.setProperty(GenerationProperty, QVariant::fromValue(generation_));
            format.setAnchor(false); format.clearProperty(QTextFormat::AnchorHref);
            auto replacement = marker.cursor;
            replacement.setCharFormat(format); require(same());
            row.cursor = QTextCursor(document_); row.cursor.setPosition(marker.cursor.selectionStart()); row.cursor.setKeepPositionOnInsert(true);
            const QPointer<Form> widget(row.widget);
            const int ordinal = row.ordinal;
            row.widget->submit = [self, widget, generation, ordinal](const QString &title) {
                if (!self || !widget || !self->current() || self->formatting_ || !self->interactive_ || self->generation_ != generation) return;
                bool owned = false;
                for (const auto &item : self->occurrences) if (item.ordinal == ordinal && item.widget == widget
                    && item.span.value("inputbox_create").toObject() == widget->control) { owned = true; break; }
                if (!owned) return;
                const auto url = editUrl(widget->control, title); const auto action = self->requestNavigate;
                if (action) action(url); // Navigation only; no HTTP client, edit text or save action.
            };
            row.widget->title->installEventFilter(this); row.widget->create->installEventFilter(this);
            occurrences.append(row); retained = true;
        }
    }
    bool seal(const std::function<int(int)> &baseOffset) {
        if (revision_ >= 0 && (!formatting_ || heldRevision_ != revision_)) return false;
        if (!document_ || !layout_ || document_->documentLayout() != layout_) return false;
        int previous = -1;
        for (auto &row : occurrences) {
            if (!row.widget || row.cursor.document() != document_) return false;
            QTextCursor cursor(document_); cursor.setPosition(row.cursor.position()); cursor.setPosition(row.cursor.position() + 1, QTextCursor::KeepAnchor);
            const auto format = cursor.charFormat().toImageFormat();
            if (cursor.selectedText() != QString(QChar::ObjectReplacementCharacter) || !cursor.charFormat().isImageFormat()
                || format.name() != row.resource || format.intProperty(OrdinalProperty) != row.ordinal
                || format.property(GenerationProperty).toULongLong() != generation_
                || format.property(SourceProperty).toByteArray() != QJsonDocument(row.span).toJson(QJsonDocument::Compact)
                || QSizeF(format.width(), format.height()) != QSizeF(row.size)) return false;
            row.basePosition = baseOffset(row.cursor.position());
            if (row.basePosition <= previous || baseOffset(row.cursor.position() + 1) != row.basePosition + 1) return false;
            previous = row.basePosition;
        }
        revision_ = document_->revision(); count_ = document_->characterCount(); return true;
    }
    bool holdFormats() {
        if (!current() || formatting_) return false;
        heldRevision_ = revision_; formatting_ = true; return true;
    }
    bool refreshRevision() {
        if (!formatting_ || heldRevision_ < 0 || heldRevision_ != revision_ || !document_ || document_->characterCount() != count_) return false;
        return seal([&](int position) {
            for (const auto &row : occurrences) {
                if (row.cursor.position() == position) return row.basePosition;
                if (row.cursor.position() + 1 == position) return row.basePosition + 1;
            }
            return -1;
        });
    }
    void releaseFormats(bool accepted) {
        if (!formatting_ || !accepted || !current() || heldRevision_ < 0) { retire(); return; }
        heldRevision_ = -1; formatting_ = false;
    }
    int toSource(int base) const { int extra = 0; for (const auto &row : occurrences) if (row.basePosition < base) extra += row.text.size() - 1; return base + extra; }
    int toBase(int source, bool after) const {
        int extra = 0;
        for (const auto &row : occurrences) {
            const int first = row.basePosition + extra, last = first + row.text.size();
            if (source < first) break;
            if (source == first) return row.basePosition;
            if (source < last) return row.basePosition + (after ? 1 : 0);
            extra += row.text.size() - 1;
        }
        return source - extra;
    }
    bool cacheText(QString base) {
        if (!current()) return false;
        const int expected = toSource(base.size());
        for (auto it = occurrences.crbegin(); it != occurrences.crend(); ++it) {
            if (it->basePosition < 0 || it->basePosition >= base.size() || base[it->basePosition] != QChar::ObjectReplacementCharacter) return false;
            base.replace(it->basePosition, 1, it->text);
        }
        semanticText_ = std::move(base); return semanticText_.size() == expected;
    }
    QString text(int first, int last) const {
        return current() && first >= 0 && last >= first && last <= semanticText_.size() ? semanticText_.mid(first, last - first) : QString();
    }
    QRectF rectangle(const Occurrence &row) const {
        if (!current()) return {};
        const QPointer<const Host> self(this);
        const auto geometry = LogicalFlow::position(document_, row.cursor.position());
        if (!self || !current() || geometry.status == LogicalFlow::Status::Refused) return {};
        const auto raw = geometry.values.value("inlineCharacterRect");
        if (!raw.isValid() && geometry.status == LogicalFlow::Status::Handled
            && LogicalFlow::finiteRect(geometry.values.value("characterRect"))
            && geometry.values.value("lineBaseline").metaType().id() == QMetaType::Double)
            return QRectF(QPointF(geometry.values.value("characterRect").toRectF().left(),
                geometry.values.value("lineBaseline").toDouble() - row.size.height()), row.size);
        if (!raw.isValid() && geometry.status == LogicalFlow::Status::Stock && row.cursor.currentTable()) {
            // A stock table cell has no projected inline rectangle. Use the
            // native in-flow image advance and baseline from its own text line.
            auto atom = row.cursor;
            atom.movePosition(QTextCursor::NextCharacter, QTextCursor::KeepAnchor);
            const auto format = atom.charFormat().toImageFormat();
            if (atom.selectedText() != QString(QChar::ObjectReplacementCharacter)
                || !atom.charFormat().isImageFormat() || format.name() != row.resource
                || format.verticalAlignment() != QTextCharFormat::AlignNormal
                || QSizeF(format.width(), format.height()) != QSizeF(row.size)) return {};
            const auto block = row.cursor.block();
            const auto origin = layout_->blockBoundingRect(block).topLeft();
            if (!self || !current() || !block.isValid() || !block.layout()) return {};
            const int offset = row.cursor.position() - block.position();
            const auto line = block.layout()->lineForTextPosition(offset);
            if (!line.isValid()) return {};
            const qreal first = line.cursorToX(offset), last = line.cursorToX(offset + 1);
            const qreal top = origin.y() + line.y() + line.ascent() - row.size.height();
            if (!std::isfinite(first) || !std::isfinite(last) || !std::isfinite(top)
                || !std::isfinite(origin.x()) || qAbs(qAbs(last - first) - row.size.width()) > qreal(1) / 64) return {};
            return QRectF(QPointF(origin.x() + qMin(first, last), top), row.size);
        }
        if (!LogicalFlow::finiteRect(raw)) return {};
        const auto rect = raw.toRectF(); constexpr qreal unit = qreal(1) / 64;
        if (rect.isEmpty() || qAbs(rect.width() - row.size.width()) > unit || qAbs(rect.height() - row.size.height()) > unit) return {};
        return rect;
    }
    QRectF rectangleAt(int position) const { for (const auto &row : occurrences) if (row.cursor.position() == position) return rectangle(row); return {}; }
    bool sync(const QPointF &rootOffset, const std::function<QPainterPath(int, const QPainterPath &)> &clip) {
        if (!current()) { retire(); return false; }
        const QPointer<Host> self(this); const auto generation = generation_;
        const auto same = [&] { return self && current() && generation_ == generation; };
        if (allocatedWidth_ != availableWidth()) scheduleMetrics();
        for (const auto &row : QList<Occurrence>(occurrences)) {
            if (!row.widget) { retire(); return false; }
            const auto rect = rectangle(row); if (!same()) return false;
            if (rect.isEmpty()) { retire(); return false; }
            QPainterPath paint; paint.addRect(rect); paint = clip(row.cursor.position(), paint).translated(-rootOffset);
            if (!same() || !row.widget) return false;
            QPainterPath viewport; viewport.addRect(viewport_->rect()); paint = paint.intersected(viewport);
            const QRect geometry((rect.topLeft() - rootOffset).toPoint(), row.size);
            row.widget->setGeometry(geometry);
            if (!same() || !row.widget) return false;
            const QRegion mask(paint.translated(-geometry.topLeft()).toFillPolygon().toPolygon());
            row.widget->setMask(mask.isEmpty() ? QRegion(-2, -2, 1, 1) : mask);
            if (!same() || !row.widget) return false;
            row.widget->show(); if (!same() || !row.widget) return false;
            row.widget->raise(); if (!same()) return false;
        }
        return true;
    }
private:
    QPointer<QTextDocument> document_;
    QPointer<QAbstractTextDocumentLayout> layout_;
    QPointer<QWidget> viewport_;
    int revision_ = -1, count_ = -1, heldRevision_ = -1, allocatedWidth_ = -1;
    quint64 generation_ = 0;
    bool formatting_ = false, interactive_ = false, metricsQueued_ = false;
    QString semanticText_;
    QJsonObject entry_;
    QString scope_;
    void scheduleMetrics() {
        if (metricsQueued_ || formatting_ || !current() || !editFormats) return;
        metricsQueued_ = true; const auto generation = generation_; const QPointer<Host> self(this);
        QTimer::singleShot(0, this, [self, generation] {
            if (!self || self->generation_ != generation || !self->current()) return;
            self->metricsQueued_ = false;
            const int width = self->availableWidth();
            if (width == self->allocatedWidth_) return;
            const auto edit = self->editFormats;
            bool accepted = false;
            try { accepted = edit && edit([self, generation, width] {
                require(self && self->formatting_ && self->generation_ == generation && self->document_);
                const auto snapshot = self->occurrences;
                for (const auto &item : snapshot) {
                    require(item.widget);
                    const auto size = item.widget->allocate(width);
                    require(self && self->formatting_ && self->generation_ == generation && self->document_ && item.widget);
                    auto found = std::find_if(self->occurrences.begin(), self->occurrences.end(), [&](const Occurrence &row) {
                        return row.ordinal == item.ordinal && row.widget == item.widget && row.span == item.span;
                    });
                    require(found != self->occurrences.end());
                    auto &row = *found; row.size = size;
                    QTextCursor cursor(self->document_); cursor.setPosition(row.cursor.position());
                    cursor.setPosition(row.cursor.position() + 1, QTextCursor::KeepAnchor);
                    auto format = cursor.charFormat().toImageFormat();
                    format.setWidth(row.size.width()); format.setHeight(row.size.height()); cursor.setCharFormat(format);
                }
                require(self && self->formatting_ && self->generation_ == generation);
                self->allocatedWidth_ = width;
            }); } catch (const std::exception &) { accepted = false; }
            if (!accepted) { if (self) self->retire(); return; }
            if (self && self->current() && self->requestSync) self->requestSync();
        });
    }
    bool eventFilter(QObject *watched, QEvent *event) override {
        if (event->type() == QEvent::FocusIn || event->type() == QEvent::KeyPress || event->type() == QEvent::MouseButtonPress) {
            if (!current() || formatting_ || !interactive_) return true;
        }
        if (event->type() == QEvent::FocusIn) {
            const QPointer<Host> self(this);
            for (const auto &row : QList<Occurrence>(occurrences)) if (row.widget && (watched == row.widget->title || watched == row.widget->create)) {
                if (reveal) reveal(row.cursor.position());
                return !self || !current();
            }
        }
        if (event->type() == QEvent::KeyPress) {
            const auto *key = static_cast<QKeyEvent *>(event);
            if (key->key() == Qt::Key_Tab || key->key() == Qt::Key_Backtab) {
                const auto move = navigate;
                if (move && move(key->key() == Qt::Key_Tab && !(key->modifiers() & Qt::ShiftModifier))) return true;
            }
        }
        return QObject::eventFilter(watched, event);
    }
};
}
