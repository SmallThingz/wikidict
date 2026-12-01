#pragma once
#include <QJsonArray>
#include <QJsonObject>
#include <QVector>
#include <optional>
#include <limits>

namespace TableCellLayers {
// Source rows are immutable. Only the exposed segment enters QTextTable's
// single-owner grid. The original ranges remain available for source queries.
// QTextTable's single-owner storage cannot merge a horizontal cell through an
// earlier rowspan. Keep the declared grid and reserve only the free prefix for
// storage; the paired layout gives this cell its complete authored width.
struct InteriorCrossing {
    int row, cell, column, columns, storageColumns;
    int underRow, underColumn, underRows;
    QVector<QVector<int>> starts;
    QJsonObject descriptor() const {
        return {{"row", row}, {"cell", cell}, {"column", column},
            {"columns", columns}, {"storage_columns", storageColumns},
            {"under_row", underRow}, {"under_column", underColumn}, {"under_rows", underRows}};
    }
};

inline std::optional<InteriorCrossing> interiorCrossingShape(const QJsonArray &rows) {
    struct Track { int end = 0, row = -1, column = -1, columns = 0; };
    QVector<Track> tracks;
    QVector<QVector<int>> starts;
    std::optional<InteriorCrossing> found;
    for (int row = 0; row < rows.size(); ++row) {
        if (!rows[row].isArray()) return {};
        const auto cells = rows[row].toArray();
        QVector<int> positions;
        int column = 0;
        for (int ordinal = 0; ordinal < cells.size(); ++ordinal) {
            if (!cells[ordinal].isObject()) return {};
            const auto cell = cells[ordinal].toObject();
            const auto w = cell.value("colspan"), h = cell.value("rowspan");
            const int width = w.toInt(-1), height = h.toInt(-1);
            if (!w.isDouble() || !h.isDouble() || width < 1 || width > 100 || height < 1 || height > 100
                || w.toDouble() != width || h.toDouble() != height) return {};
            while (column < tracks.size() && tracks[column].end > row) ++column;
            if (column > std::numeric_limits<int>::max() - width) return {};
            if (tracks.size() < column + width) tracks.resize(column + width);
            positions.append(column);
            int storage = width;
            for (int x = column; x < column + width; ++x) {
                const auto prior = tracks[x];
                if (prior.end <= row) continue;
                // One interior crossing, ending over one complete vertical
                // column. More complex overlap graphs retain the strict path.
                if (found || height != 1 || x != column + width - 1 || x == column
                    || prior.columns != 1 || prior.column != x || prior.row >= row || prior.end <= row + 1)
                    return {};
                storage = width - 1;
                found = InteriorCrossing{row, ordinal, column, width, storage,
                    prior.row, prior.column, prior.end - prior.row, {}};
            }
            for (int x = column; x < column + storage; ++x)
                tracks[x] = {row + qMin(height, int(rows.size()) - row), row, column, storage};
            // Do not overwrite the older track beneath the crossing. Later
            // source cells must still skip it, including the final source row.
            column += width;
        }
        starts.append(positions);
    }
    if (found) found->starts = starts;
    return found;
}

inline std::optional<InteriorCrossing> interiorCrossing(const QJsonObject &table) {
    // No new typed-style, border arbitration, nested owner or paged route.
    if (table.contains("style") || table.contains("geometry")) return {};
    QJsonArray rows;
    for (const auto &value : table.value("rows").toArray()) {
        if (!value.isObject()) return {};
        const auto row = value.toObject();
        if (row.size() != 1 || !row.value("cells").isArray()) return {};
        QJsonArray cells;
        for (const auto &item : row.value("cells").toArray()) {
            if (!item.isObject()) return {};
            const auto cell = item.toObject();
            if (cell.contains("style") || cell.contains("box_height")) return {};
            cells.append(QJsonObject{{"rowspan", cell.value("rowspan")}, {"colspan", cell.value("colspan")}});
        }
        rows.append(cells);
    }
    return interiorCrossingShape(rows);
}

struct FooterOverlap {
    int lowerRow, lowerCell, lowerColumn, lowerDeclaredRows;
    int upperRow, upperCell, upperColumns;
    int exposedRows() const { return upperRow - lowerRow; }
};

inline std::optional<FooterOverlap> finalCellCover(const QJsonObject &table, int cellBorder,
                                                  bool rendererDefaultBorder = false) {
    const QJsonArray rows = table.value("rows").toArray();
    if (rows.size() < 2) return {};
    const auto last = rows.last().toObject().value("cells").toArray();
    if (last.size() != 1) return {};
    const auto footer = last.first().toObject();
    const int width = footer.value("colspan").toInt(1);
    if (width <= 1 || width > 100 || footer.value("rowspan").toInt(1) != 1) return {};
    // Collapsed border arbitration and nonzero separate-cell gaps are painted
    // independently of a cell background. A covering fill cannot prove these
    // edges are hidden. Keep them on the unsimplified path.
    const auto tableStyle = table.value("style").toObject();
    const auto geometry = table.value("geometry").toObject();
    // A legacy table with no authored table geometry or style uses the same
    // one-pixel solid Reader border on every cell. At the covering seam both
    // incident edges use that same collapsed stroke. Keep that border in the
    // emitted table while applying the existing empty-cell projection.
    const bool uniformDefaultBorder = rendererDefaultBorder && cellBorder == 1 &&
        !table.contains("geometry") && !table.contains("style");
    if ((cellBorder != 0 && !uniformDefaultBorder) || geometry.value("cell_spacing").toInt() != 0
        || tableStyle.contains("corner_radii") || tableStyle.contains("opacity")) return {};
    for (const auto &value : rows) {
        const auto row = value.toObject();
        if (row.size() != 1 || !row.contains("cells")) return {};
        for (const auto &item : row.value("cells").toArray()) {
            const auto style = item.toObject().value("style").toObject();
            if (style.contains("border") || style.contains("border_edges")) return {};
        }
    }
    struct Track { int end = 0, start = 0, ordinal = 0; };
    QVector<Track> tracks(width);
    const int lastRow = int(rows.size()) - 1;
    for (int row = 0; row < lastRow; ++row) {
        int column = 0, ordinal = 0;
        const auto cells = rows.at(row).toObject().value("cells").toArray();
        for (const auto &value : cells) {
            while (column < width && tracks[column].end > row) ++column;
            const auto cell = value.toObject();
            const int w = cell.value("colspan").toInt(1), h = cell.value("rowspan").toInt(1);
            if (w < 1 || h < 1 || w > width-column) return {};
            for (int x = column; x < column+w; ++x) {
                if (tracks[x].end > row) return {};
                tracks[x] = {row + qMin(h, lastRow+1-row), row, ordinal};
            }
            column += w;
            ++ordinal;
        }
    }
    std::optional<FooterOverlap> overlap;
    for (int x = 0; x < width; ++x) {
        const auto &track = tracks[x];
        if (track.end <= lastRow) continue;
        if (x == 0 || overlap) return {};
        const auto source = rows.at(track.start).toObject().value("cells").toArray().at(track.ordinal).toObject();
        if (source.value("colspan").toInt(1) != 1 || !source.value("spans").isArray()
            || !source.value("spans").toArray().isEmpty() || source.value("nested_table").isObject()
            || source.value("blocks").isArray()) return {};
        // Layer flattening is lossless for a source-empty, undecorated lower
        // cell. An authored lower paint requires a fully opaque upper fill;
        // independently outlined edges require a dedicated paint pass.
        const auto lowerStyle = source.value("style").toObject();
        for (const auto &key : lowerStyle.keys())
            if (key != "width" && key != "min_width") return {};
        const auto upperStyle = footer.value("style").toObject();
        if (upperStyle.contains("opacity") && upperStyle.value("opacity").toDouble(-1) != 1) return {};
        if (source.value("background").isString() || tableStyle.contains("background")) {
            const auto color = footer.value("background").toString();
            if (color.size() != 7 || !color.startsWith('#')) return {};
            for (const auto digit : color.sliced(1))
                if (!QStringLiteral("0123456789abcdef").contains(digit)) return {};
        }
        overlap = FooterOverlap{track.start, track.ordinal, x, source.value("rowspan").toInt(), lastRow, 0, width};
    }
    return overlap;
}
}
