#pragma once

#include "CompiledBoxAudio.hpp"
#include <QImage>
#include <QPainter>
#include <QPainterPath>
#include <QPointer>
#include <QRegion>
#include <QVector>
#include <QWidget>
#include <algorithm>
#include <utility>

// The native control owns its border-box allocation. This mouse-transparent
// sibling paints decoration only; shadow bounds never enter advance or hitbox.
namespace CompiledBoxAudio {
class Paint final : public QWidget {
public:
    explicit Paint(Source source, QWidget *viewport) : QWidget(viewport), source_(std::move(source)) {
        setAttribute(Qt::WA_TransparentForMouseEvents);
        setAttribute(Qt::WA_NoSystemBackground);
        setFocusPolicy(Qt::NoFocus);
        setObjectName(QStringLiteral("readingBoxAudioDecoration"));
        hide();
    }
    QRectF bounds() const { return bounds_; }
    void allocation(QSizeF size, qreal cssScale, qreal dpr) {
        if (size == size_ && cssScale == scale_ && dpr == dpr_) return;
        need(std::isfinite(size.width()) && std::isfinite(size.height()) && size.width() > 0 && size.height() > 0
            && std::isfinite(cssScale) && cssScale > 0 && std::isfinite(dpr) && dpr > 0);
        const QRectF border(QPointF(), size);
        const qreal sigma = source_.blur * cssScale * dpr / 2;
        // A finite native raster domain. Refuse oversized inputs before allocation.
        need(sigma >= 0 && sigma <= 64 && size.width() * dpr <= 4096 && size.height() * dpr <= 4096);
        const int support = int(std::ceil(3 * sigma));
        const auto shadow = border.adjusted(-source_.spread * cssScale, -source_.spread * cssScale,
                                             source_.spread * cssScale, source_.spread * cssScale)
                                  .translated(source_.shadowOffset * cssScale);
        QRectF bounds = border;
        if (source_.hasShadow && source_.alpha > 0 && !shadow.isEmpty())
            bounds = bounds.united(shadow.adjusted(-support / dpr, -support / dpr, support / dpr, support / dpr));
        // Raster edges are rounded outward; the border box itself is unchanged.
        for (qreal edge : {bounds.left(), bounds.right(), bounds.top(), bounds.bottom()})
            need(std::isfinite(edge * dpr) && std::abs(edge * dpr) <= 65536);
        const auto deviceBounds = QRectF(bounds.topLeft() * dpr, bounds.size() * dpr).toAlignedRect();
        need(deviceBounds.width() > 0 && deviceBounds.height() > 0
            && qint64(deviceBounds.width()) * deviceBounds.height() <= (1 << 20));
        bounds = QRectF(deviceBounds.x() / dpr, deviceBounds.y() / dpr,
                        deviceBounds.width() / dpr, deviceBounds.height() / dpr);
        QImage raster(deviceBounds.size(), QImage::Format_ARGB32_Premultiplied);
        need(!raster.isNull()); raster.fill(Qt::transparent);
        if (source_.hasShadow && source_.alpha > 0 && !shadow.isEmpty()) {
            QImage mask(deviceBounds.size(), QImage::Format_ARGB32_Premultiplied);
            need(!mask.isNull()); mask.fill(Qt::transparent);
            {
                QPainter p(&mask); p.setRenderHint(QPainter::Antialiasing); p.setPen(Qt::NoPen); p.setBrush(Qt::white);
                p.scale(dpr, dpr); p.translate(-bounds.topLeft());
                const qreal radius = qMax(qreal(0), (source_.radius + source_.spread) * cssScale);
                p.drawRoundedRect(shadow, qMin(radius, shadow.width() / 2), qMin(radius, shadow.height() / 2));
            }
            const int width = mask.width(), height = mask.height();
            QVector<float> horizontal(width * height);
            QVector<double> kernel(2 * support + 1, 1);
            double total = 0;
            for (int k = -support; k <= support; ++k) {
                const double weight = sigma > 0 ? std::exp(-double(k) * k / (2 * sigma * sigma)) : 1;
                kernel[k + support] = weight; total += weight;
            }
            for (auto &weight : kernel) weight /= total;
            for (int y = 0; y < height; ++y) {
                const auto *line = reinterpret_cast<const QRgb *>(mask.constScanLine(y));
                for (int x = 0; x < width; ++x) {
                    double a = 0;
                    for (int k = -support; k <= support; ++k)
                        if (x + k >= 0 && x + k < width) a += qAlpha(line[x + k]) * kernel[k + support];
                    horizontal[y * width + x] = float(a);
                }
            }
            for (int y = 0; y < height; ++y) {
                auto *line = reinterpret_cast<QRgb *>(raster.scanLine(y));
                for (int x = 0; x < width; ++x) {
                    double a = 0;
                    for (int k = -support; k <= support; ++k)
                        if (y + k >= 0 && y + k < height) a += horizontal[(y + k) * width + x] * kernel[k + support];
                    const int alpha = qBound(0, qRound(a * source_.alpha), 255);
                    line[x] = qRgba((source_.shadowColor.red() * alpha + 127) / 255,
                                   (source_.shadowColor.green() * alpha + 127) / 255,
                                   (source_.shadowColor.blue() * alpha + 127) / 255, alpha);
                }
            }
        }
        {
            QPainter p(&raster); p.setRenderHint(QPainter::Antialiasing); p.scale(dpr, dpr); p.translate(-bounds.topLeft());
            const qreal radius = qMin(source_.radius * cssScale, qMin(size.width(), size.height()) / 2);
            QPainterPath outside; outside.addRoundedRect(border, radius, radius);
            p.fillPath(outside, source_.background);
            const qreal stroke = source_.borderWidth * cssScale;
            if (stroke > 0) {
                QPainterPath inside; const auto inner = border.adjusted(stroke, stroke, -stroke, -stroke);
                if (!inner.isEmpty()) inside.addRoundedRect(inner, qMax(qreal(0), radius - stroke), qMax(qreal(0), radius - stroke));
                p.fillPath(outside.subtracted(inside), source_.border);
            }
        }
        raster.setDevicePixelRatio(dpr);
        size_ = size; scale_ = cssScale; dpr_ = dpr; bounds_ = bounds; image_ = std::move(raster); update();
    }
    bool place(const QRectF &border, const QPainterPath &visible) {
        const QPointer<Paint> self(this);
        const auto paint = bounds_.translated(border.topLeft()); const auto geometry = paint.toAlignedRect();
        setGeometry(geometry); if (!self) return false;
        imageOrigin_ = paint.topLeft() - geometry.topLeft();
        const QRegion mask(visible.translated(-geometry.topLeft()).toFillPolygon().toPolygon());
        setMask(mask.isEmpty() ? QRegion(-2, -2, 1, 1) : mask);
        if (!self) return false;
        show(); if (!self) return false;
        update(); return true;
    }
protected:
    void paintEvent(QPaintEvent *) override { QPainter p(this); p.drawImage(imageOrigin_, image_); }
private:
    Source source_;
    QSizeF size_;
    qreal scale_ = 0, dpr_ = 0;
    QRectF bounds_;
    QPointF imageOrigin_;
    QImage image_;
};
} // namespace CompiledBoxAudio
