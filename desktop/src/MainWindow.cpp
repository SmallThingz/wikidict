#include "MainWindow.hpp"
#include "LibraryDialog.hpp"
#include <smallthingz/desktop_ui.hpp>
#include <smallthingz/pane.hpp>
#include <QtWidgets>
#include <QtConcurrent/QtConcurrentRun>
#include <QTextBoundaryFinder>

using namespace smallthingz;

static QJsonObject json(const QByteArray &data) { return QJsonDocument::fromJson(data).object(); }
static QJsonObject entry(const QByteArray &data) { return json(data)["entries"].toArray().at(0).toObject(); }
static QString textOf(const QJsonObject &block) { return block["spans"].toArray().at(0)["text"].toString(); }

static QString clueFor(const QJsonObject &entry) {
    for (const QJsonValue section : entry["sections"].toArray())
        for (const QJsonValue block : section["blocks"].toArray())
            if (block["kind"] == "definition") return textOf(block.toObject());
    return {};
}

static SavedWord savedWordForOrigin(const QJsonObject &entry, const QString &root, const QString &edition) {
    SavedWord word;
    word.title = entry.value(QStringLiteral("title")).toString();
    word.language = entry.value(QStringLiteral("language")).toString();
    word.kind = entry.value(QStringLiteral("kind")).toString();
    word.clue = clueFor(entry);
    word.originRoot = root;
    word.originEdition = edition;
    word.key = QString::fromUtf8(QJsonDocument(QJsonArray{word.originRoot, word.originEdition, word.kind, word.language, word.title}).toJson(QJsonDocument::Compact));
    word.lastViewed = QDateTime::currentMSecsSinceEpoch();
    word.views = 1;
    return word;
}

MainWindow::MainWindow(DesktopUi &desktop, QString root, QString word) : desktop_(desktop) {
    applyTheme();
    setWindowTitle(tr("WikiDict"));
    resize(1080, 720);
    auto *bar = addToolBar(tr("Dictionary"));
    bar->setMovable(false);
    bar->setToolButtonStyle(Qt::ToolButtonIconOnly);
    auto command = [&](QString label, QString icon, QStyle::StandardPixmap fallback, QKeySequence key, auto fn) {
        auto *action = bar->addAction(systemIcon(*this, icon, fallback), label, this, fn);
        action->setShortcut(key);
        return action;
    };
    library_ = command(tr("Library"), "folder", QStyle::SP_DirOpenIcon, QKeySequence::Open, [this]{ chooseRoot(); });
    auto *primary = qobject_cast<QToolButton *>(bar->widgetForAction(library_));
    primary->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    primary->setProperty("smallthingzPrimary", true);
    bar->addSeparator();
    back_ = command(tr("Back"), "go-previous", QStyle::SP_ArrowBack, QKeySequence::Back, [this]{ open(visits_.at(--visit_), false); });
    forward_ = command(tr("Forward"), "go-next", QStyle::SP_ArrowForward, QKeySequence::Forward, [this]{ open(visits_.at(++visit_), false); });
    random_ = command(tr("Random word"), "view-refresh", QStyle::SP_BrowserReload, QKeySequence("Ctrl+R"), [this]{
        if (learning_.settings().randomPool == "all") return open();
        auto words = learningPool();
        if (words.isEmpty()) statusBar()->showMessage(tr("No words in the selected collection"), 3500);
        else openSavedWord(words.at(QRandomGenerator::global()->bounded(words.size())));
    });
    search_ = new QLineEdit;
    search_->setPlaceholderText(tr("Search words"));
    search_->setClearButtonEnabled(true);
    search_->addAction(systemIcon(*this, "edit-find", QStyle::SP_FileDialogContentsView), QLineEdit::LeadingPosition);
    bar->addWidget(search_);
    actionsFor(*this)(nullptr, tr("Search"), QKeySequence::Find, [this]{ search_->setFocus(); search_->selectAll(); });
    bar->addSeparator();
    command(tr("History"), "clock", QStyle::SP_FileDialogDetailedView, QKeySequence("Ctrl+H"), [this]{ showLearningDialog(0); });
    auto *saved = command(tr("Bookmarks"), "bookmarks", QStyle::SP_DirLinkIcon, QKeySequence("Ctrl+B"), [this]{ showLearningDialog(1); });
    qobject_cast<QToolButton *>(bar->widgetForAction(saved))->setToolButtonStyle(Qt::ToolButtonTextOnly);
    auto *learn = command(tr("Learn"), "view-grid", QStyle::SP_FileDialogListView, QKeySequence("Ctrl+L"), [this]{ showLearningDialog(2); });
    qobject_cast<QToolButton *>(bar->widgetForAction(learn))->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    command(tr("Settings"), "preferences-system", QStyle::SP_FileDialogInfoView, QKeySequence("Ctrl+,"), [this]{ showLearningDialog(3); });

    split_ = new QSplitter;
    split_->setChildrenCollapsible(false);
    setCentralWidget(split_);
    results_ = new QListWidget;
    results_->setUniformItemSizes(true);
    results_->setSpacing(spacing(*this) / 2);
    results_->setMinimumWidth(fontMetrics().horizontalAdvance("Dictionary language"));
    results_->setFrameShape(QFrame::NoFrame);
    results_->viewport()->setAutoFillBackground(false);
    auto *side = new Pane(tr("Words"), results_, split_);
    language_ = new QComboBox;
    language_->setAccessibleName(tr("Dictionary language"));
    side->header()->addWidget(language_);
    count_ = new QLabel;
    side->box()->addWidget(count_);
    more_ = new QPushButton(tr("Show more"));
    side->box()->addWidget(more_);
    reader_ = new QTextBrowser;
    reader_->setOpenLinks(false);
    reader_->setFrameShape(QFrame::NoFrame);
    reader_->viewport()->setAutoFillBackground(false);
    page_ = new Pane(tr("WikiDict"), reader_, split_, Surface::Content);
    auto *save = new QToolButton;
    bookmark_ = actionsFor(*this)(nullptr, tr("Save word"), QKeySequence("Ctrl+D"), [this]{
        learning_.toggleBookmark(current_);
        updateActions();
    });
    save->setToolButtonStyle(Qt::ToolButtonTextOnly);
    bookmark_->setCheckable(true);
    save->setDefaultAction(bookmark_);
    page_->header()->addWidget(save);
    for (int step : {-1, 1}) {
        auto *zoom = new IconButton(step > 0 ? tr("Larger text") : tr("Smaller text"),
            step > 0 ? "list-add" : "list-remove", step > 0 ? QStyle::SP_ArrowUp : QStyle::SP_ArrowDown);
        zoom->setShortcut(step > 0 ? QKeySequence::ZoomIn : QKeySequence::ZoomOut);
        connect(zoom, &QToolButton::clicked, this, [this, step]{
            if (reader_->font().pointSize() + step >= 8 && reader_->font().pointSize() + step <= 32) reader_->zoomIn(step);
        });
        page_->header()->addWidget(zoom);
    }
    split_->setSizes({width() / 4, width() * 3 / 4});
    split_->setStretchFactor(1,1);
    auto *timer = new QTimer(this);
    timer->setSingleShot(true);
    connect(search_, &QLineEdit::textChanged, timer, [timer]{ timer->start(75); });
    connect(timer, &QTimer::timeout, this, [this]{ search(); });
    connect(search_, &QLineEdit::returnPressed, this, [this,timer]{
        timer->stop(); search();
        if (results_->count()) open(results_->item(0)->text());
    });
    connect(results_, &QListWidget::currentTextChanged, this, [this](QString word){ if (!word.isEmpty()) open(word); });
    connect(more_, &QPushButton::clicked, this, [this]{ search(true); });
    connect(language_, &QComboBox::activated, this, [this]{ load(root_, language_->currentText()); });
    connect(reader_, &QTextBrowser::anchorClicked, this, [this](const QUrl &url){
        if (url.scheme() == "library") return chooseRoot();
        if (url.scheme() != "section") return;
        int index = url.path().toInt();
        if (!folded_.remove(index)) folded_.insert(index);
        render();
    });
    QSettings prefs;
    restoreGeometry(prefs.value("reader/geometry").toByteArray());
    split_->restoreState(prefs.value("reader/splitter").toByteArray());
    if (root.isEmpty()) {
        root = prefs.value("reader/root", QStandardPaths::writableLocation(QStandardPaths::AppDataLocation) + "/dictionaries").toString();
        if (word.isEmpty()) word = prefs.value("reader/word").toString();
    }
    load(root, prefs.value("reader/language").toString(), word);
}

MainWindow::~MainWindow() {
    QSettings prefs;
    prefs.setValue("reader/geometry", saveGeometry());
    prefs.setValue("reader/splitter", split_->saveState());
}

void MainWindow::applyTheme() {
    const auto theme = learning_.settings().theme;
    desktop_.setThemeMode(theme == "dark" ? ThemeMode::Dark : theme == "light" ? ThemeMode::Light : ThemeMode::System);
}

void MainWindow::chooseRoot() {
    if (loading_) return;
    LibraryDialog dialog(this, root_);
    dialog.exec();
    if (dialog.libraryChanged() || dialog.originalRootChanged()) load(dialog.selectedRoot(), language_->currentText());
}

void MainWindow::updateActions() {
    library_->setEnabled(!loading_);
    search_->setEnabled(bool(api_));
    language_->setVisible(language_->count() > 0);
    language_->setEnabled(bool(api_));
    random_->setEnabled(bool(api_));
    back_->setEnabled(visit_ > 0);
    forward_->setEnabled(visit_ + 1 < visits_.size());
    bookmark_->setEnabled(!currentEntry_.isEmpty());
    bookmark_->setChecked(learning_.isBookmarked(current_.key));
    bookmark_->setText(bookmark_->isChecked() ? tr("★ Saved") : tr("☆ Save"));
}

void MainWindow::load(QString root, QString language, QString word) {
    if (loading_) return;
    root_ = QDir(root).absolutePath();
    loading_ = true;
    visits_.clear();
    visit_ = -1;
    api_.reset();
    sampleWords_.clear();
    currentEntry_ = {};
    current_ = {};
    language_->clear();
    search_->clear();
    results_->clear();
    more_->hide();
    count_->clear();
    page_->setTitle(tr("WikiDict"));
    reader_->setPlainText(tr("Opening dictionaries…"));
    updateActions();

    struct Dataset {
        std::shared_ptr<DictApi> api;
        QStringList languages;
        QString error;
        QVector<SavedWord> sample;
    };
    auto *watch = new QFutureWatcher<Dataset>(this);
    connect(watch, &QFutureWatcherBase::finished, this, [this,watch,word]{
        watch->deleteLater();
        auto data = watch->result();
        loading_ = false;
        api_ = data.api;
        sampleWords_ = std::move(data.sample);
        language_->addItems(data.languages);
        updateActions();
        if (!api_) {
            reader_->setHtml(data.error.isEmpty()
                ? tr("<h1>Add a dictionary</h1><p>Open the library to download a dictionary or import a WikiBlob file.</p><p><a href='library:open'>Open library</a></p>")
                : data.error.toHtmlEscaped());
            return;
        }
        language_->setCurrentText(api_->language());
        QSettings prefs;
        prefs.setValue("reader/root", root_);
        prefs.setValue("reader/language", api_->language());
        prefs.remove("reader/word");
        search();
        search_->setFocus();
        reader_->setPlainText(tr("Select a word or type in the search field."));
        if (!word.isEmpty()) open(word);
        else if (results_->count()) results_->setCurrentRow(0);
    });
    watch->setFuture(QtConcurrent::run([root = root_, language]{
        Dataset data;
        try {
            LibraryStorage::recoverPendingMutation(root);
            if (!QDir(root + "/languages").exists()) return data;
            auto api = std::make_shared<DictApi>(root);
            data.languages = json(api->languages())["languages"].toVariant().toStringList();
            if (data.languages.isEmpty()) return data;
            api->select(data.languages.contains(language) ? language : data.languages.first(), "language");
            data.api = api;
            const auto edition = LibraryStorage::editionIdentity(root);
            QSet<QString> seen;
            for (int i=0; i<32; ++i) {
                auto item = savedWordForOrigin(entry(api->random()), root, edition);
                if (!item.clue.isEmpty() && !seen.contains(item.key)) data.sample.append(item);
                seen.insert(item.key);
            }
        } catch (const std::exception &error) { data.error = QString::fromUtf8(error.what()); }
        return data;
    }));
}

void MainWindow::search(bool more) {
    if (!api_) return;
    try {
        const QSignalBlocker block(results_);
        if (!more) results_->clear();
        auto response = json(api_->search(search_->text().trimmed(), 100, results_->count()));
        for (const QJsonValue match : response["matches"].toArray()) results_->addItem(match["title"].toString());
        more_->setVisible(response["has_more"].toBool());
        auto total = response["total_matches"].toInteger();
        count_->setText(total ? tr("%L1 matches").arg(total) : tr("No matches"));
    } catch (const std::exception &e) { count_->setText(QString::fromUtf8(e.what())); }
}

void MainWindow::openSavedWord(SavedWord word) {
    if (loading_) return;
    if (!api_ || api_->language() != word.language || root_ != word.originRoot)
        load(word.originRoot, word.language, word.title);
    else open(word.title);
}

void MainWindow::open(QString title, bool visit) {
    if (!api_) return;
    try {
        auto next = entry(title.isEmpty() ? api_->random() : api_->lookup(title));
        if (next.isEmpty()) {
            statusBar()->showMessage(tr("Word not found"), 3000);
            return;
        }
        currentEntry_ = next;
        current_ = savedWordForOrigin(next, root_, LibraryStorage::editionIdentity(root_));
        if (visit && visits_.value(visit_) != current_.title) {
            visits_.resize(++visit_);
            visits_.append(current_.title);
        }
        QSettings().setValue("reader/word", current_.title);
        learning_.record(current_);
        updateActions();
        const QSignalBlocker block(results_);
        auto matches = results_->findItems(current_.title, Qt::MatchExactly | Qt::MatchCaseSensitive);
        results_->setCurrentItem(matches.value(0));
        page_->setTitle(current_.language);
        resetFolding();
        reader_->verticalScrollBar()->setValue(0);
    } catch (const std::exception &e) { statusBar()->showMessage(QString::fromUtf8(e.what()), 5000); }
}

void MainWindow::resetFolding() {
    folded_.clear();
    int i = 0;
    for (const QJsonValue section : currentEntry_["sections"].toArray()) {
        auto heading = section["title"].toString().toLower();
        if ((learning_.settings().collapsePronunciation && heading.startsWith("pronunciation")) ||
            (learning_.settings().collapseEtymology && heading.startsWith("etymology"))) folded_.insert(i);
        ++i;
    }
    render();
}

void MainWindow::render() {
    if (currentEntry_.isEmpty()) return;
    auto y = reader_->verticalScrollBar()->value();
    bool parentFolded = false;
    QString html = "<h1>" + current_.title.toHtmlEscaped() + "</h1>";
    int index = 0;
    for (const QJsonValue section : currentEntry_["sections"].toArray()) {
        bool child = section["level"].toInt() == 4;
        if (child && parentFolded) { ++index; continue; }
        bool folded = folded_.contains(index);
        if (!child) parentFolded = folded;
        html += QString(child ? "<h4><a href='section:%1'>%2 %3</a></h4>" : "<h3><a href='section:%1'>%2 %3</a></h3>").arg(index++)
            .arg(folded ? "▸" : "▾", section["title"].toString().toHtmlEscaped());
        if (folded) continue;
        for (const QJsonValue block : section["blocks"].toArray()) {
            auto text = textOf(block.toObject()).toHtmlEscaped().replace("\n", "<br>");
            if (block["kind"] == "example") html += "<blockquote><i>" + text + "</i></blockquote>";
            else if (block["kind"] == "definition")
                html += "<p><b>" + block["number"].toString().toHtmlEscaped() + ".</b> " + text + "</p>";
            else html += "<p>" + text + "</p>";
        }
    }
    reader_->setHtml(html);
    reader_->verticalScrollBar()->setValue(y);
}

void MainWindow::showLearningDialog(int tab) {
    QDialog dialog(this);
    dialog.setObjectName(QStringLiteral("learningDialog"));
    dialog.setWindowTitle(QStringLiteral("Saved words & learning"));
    dialog.resize(760, 620);
    auto *layout = new QVBoxLayout(&dialog);
    auto *tabs = new QTabWidget(&dialog);
    tabs->setObjectName(QStringLiteral("learningDialogTabs"));
    layout->addWidget(tabs, 1);
    // Lists already own their scrolling. Keep the larger practice/settings
    // pages contained so a hidden page cannot push Close off a small display.
    const auto addScrollablePage = [tabs](QWidget *page, const QString &label, const QString &name) {
        auto *scroll = new QScrollArea(tabs);
        scroll->setObjectName(name);
        scroll->setFrameShape(QFrame::NoFrame);
        scroll->setFocusPolicy(Qt::NoFocus);
        scroll->setWidgetResizable(true);
        scroll->setWidget(page);
        tabs->addTab(scroll, label);
    };

    auto makeWordList = [&](const QVector<SavedWord> &words) {
        auto *list = new QListWidget(tabs);
        for (const SavedWord &word : words) {
            const QString origin = word.originEdition.isEmpty() ? QStringLiteral("Unknown edition") : word.originEdition;
            auto *item = new QListWidgetItem(QStringLiteral("%1 · %2 · %3\n%4").arg(word.title, word.language, origin, word.clue), list);
            item->setData(Qt::UserRole, word.key);
            item->setToolTip(word.originRoot.isEmpty() ? QStringLiteral("Original dictionary unknown") : QDir::toNativeSeparators(word.originRoot));
        }
        return list;
    };
    const auto addWordList = [](QVBoxLayout *layout, QListWidget *list, const QString &emptyText) {
        auto *empty = new QLabel(emptyText);
        empty->setObjectName(QStringLiteral("savedWordsEmpty"));
        empty->setTextFormat(Qt::PlainText);
        empty->setTextInteractionFlags(Qt::NoTextInteraction);
        empty->setFocusPolicy(Qt::NoFocus);
        empty->setAlignment(Qt::AlignLeft | Qt::AlignTop);
        layout->addWidget(list, 1);
        layout->addWidget(empty, 1);
        return empty;
    };

    auto *historyPage = new QWidget(tabs);
    auto *historyLayout = new QVBoxLayout(historyPage);
    auto *historyList = makeWordList(learning_.history());
    auto *clearHistory = new QPushButton(QStringLiteral("Clear history"), historyPage);
    clearHistory->setEnabled(!learning_.history().isEmpty());
    auto *removeHistory = new QPushButton(QStringLiteral("Remove selected word"), historyPage);
    auto *historyEmpty = addWordList(historyLayout, historyList, QStringLiteral("No history yet."));
    historyLayout->addWidget(removeHistory);
    historyLayout->addWidget(clearHistory);
    tabs->addTab(historyPage, QStringLiteral("History"));
    auto *bookmarkPage = new QWidget(tabs);
    auto *bookmarkLayout = new QVBoxLayout(bookmarkPage);
    auto *bookmarkList = makeWordList(learning_.bookmarks());
    auto *removeBookmark = new QPushButton(QStringLiteral("Remove selected bookmark"), bookmarkPage);
    auto *bookmarkEmpty = addWordList(bookmarkLayout, bookmarkList, QStringLiteral("No bookmarks yet."));
    bookmarkLayout->addWidget(removeBookmark);
    tabs->addTab(bookmarkPage, QStringLiteral("Bookmarks"));

    const auto selectedWordItem = [](QListWidget *list) -> QListWidgetItem * {
        const auto selected = list->selectedItems();
        if (selected.size() != 1) return nullptr;
        auto *item = selected.first();
        return (item->flags() & Qt::ItemIsEnabled) &&
            !item->data(Qt::UserRole).toString().isEmpty() ? item : nullptr;
    };
    const auto updateEmptyWordList = [](QListWidget *list, QLabel *empty) {
        const bool hasWords = list->count() != 0;
        list->setVisible(hasWords);
        empty->setVisible(!hasWords);
    };
    updateEmptyWordList(historyList, historyEmpty);
    updateEmptyWordList(bookmarkList, bookmarkEmpty);
    auto updateWordRemoval = [&] {
        removeHistory->setEnabled(selectedWordItem(historyList) != nullptr);
        removeBookmark->setEnabled(selectedWordItem(bookmarkList) != nullptr);
    };
    connect(historyList, &QListWidget::itemSelectionChanged, &dialog, updateWordRemoval);
    connect(bookmarkList, &QListWidget::itemSelectionChanged, &dialog, updateWordRemoval);
    updateWordRemoval();

    auto openFrom = [&](QListWidgetItem *item, const QVector<SavedWord> &words) {
        if (!item || !(item->flags() & Qt::ItemIsEnabled)) return;
        const QString key = item->data(Qt::UserRole).toString();
        const auto it = std::find_if(words.cbegin(), words.cend(), [&](const SavedWord &word) { return word.key == key; });
        if (it != words.cend()) { dialog.accept(); openSavedWord(*it); }
    };
    connect(historyList, &QListWidget::itemActivated, &dialog, [&](QListWidgetItem *item) { openFrom(item, learning_.history()); });
    connect(bookmarkList, &QListWidget::itemActivated, &dialog, [&](QListWidgetItem *item) { openFrom(item, learning_.bookmarks()); });
    connect(clearHistory, &QPushButton::clicked, &dialog, [&] {
        if (QMessageBox::question(&dialog, QStringLiteral("Clear history?"), QStringLiteral("Remove all viewed words from history? Saved words and learning scores will stay."), QMessageBox::Yes | QMessageBox::No, QMessageBox::No) != QMessageBox::Yes) return;
        learning_.clearHistory(); historyList->clear();
        clearHistory->setEnabled(false);
        updateEmptyWordList(historyList, historyEmpty);
        updateWordRemoval();
    });
    connect(removeHistory, &QPushButton::clicked, &dialog, [&] {
        auto *item = selectedWordItem(historyList);
        if (!item) return;
        learning_.removeHistory(item->data(Qt::UserRole).toString());
        delete item;
        updateEmptyWordList(historyList, historyEmpty);
        updateWordRemoval();
        clearHistory->setEnabled(!learning_.history().isEmpty());
    });
    connect(removeBookmark, &QPushButton::clicked, &dialog, [&] {
        auto *item = selectedWordItem(bookmarkList); if (!item) return;
        learning_.removeBookmark(item->data(Qt::UserRole).toString()); delete item;
        updateEmptyWordList(bookmarkList, bookmarkEmpty);
        updateWordRemoval();
        if (currentEntry_.isEmpty()) return;
        updateActions();
    });
    QVector<SavedWord> pool = learningPool();
    auto shuffled = [](QVector<SavedWord> values) {
        for (qsizetype i = values.size() - 1; i > 0; --i) {
            const qsizetype j = QRandomGenerator::global()->bounded(static_cast<int>(i + 1));
            values.swapItemsAt(i, j);
        }
        return values;
    };

    auto *learnPage = new QWidget(tabs);
    auto *learnLayout = new QVBoxLayout(learnPage);
    auto *gamePicker = new QComboBox(learnPage);
    auto *poolStatus = new QLabel(learnPage);
    poolStatus->setWordWrap(true);
    gamePicker->addItems({QStringLiteral("Definition quiz"), QStringLiteral("Flashcards"), QStringLiteral("Unscramble")});
    auto *games = new QStackedWidget(learnPage);
    learnLayout->addWidget(gamePicker);
    learnLayout->addWidget(poolStatus);
    learnLayout->addWidget(games, 1);
    addScrollablePage(learnPage, QStringLiteral("Learn"), QStringLiteral("learningPracticeScroll"));

    auto *quizPage = new QWidget(games);
    auto *quizLayout = new QVBoxLayout(quizPage);
    auto *quizScore = new QLabel(QStringLiteral("0 / 0"), quizPage);
    auto *quizClue = new QLabel(quizPage);
    quizClue->setTextFormat(Qt::PlainText);
    quizClue->setWordWrap(true);
    quizClue->setTextInteractionFlags(Qt::TextSelectableByMouse);
    quizLayout->addWidget(quizScore);
    quizLayout->addWidget(quizClue, 1);
    QVector<QPushButton *> quizButtons;
    for (int i = 0; i < 4; ++i) { auto *button = new QPushButton(quizPage); quizButtons.push_back(button); quizLayout->addWidget(button); }
    auto *quizNext = new QPushButton(QStringLiteral("Next"), quizPage);
    quizLayout->addWidget(quizNext);
    games->addWidget(quizPage);
    SavedWord quizAnswer;
    int quizRight = 0;
    int quizTotal = 0;
    auto populateQuiz = [&] {
        if (quizTotal >= learning_.settings().quizLength) { quizRight = 0; quizTotal = 0; }
        quizScore->setText(QStringLiteral("%1 / %2 · %3 questions").arg(quizRight).arg(quizTotal).arg(learning_.settings().quizLength));
        QSet<QString> distinctTitles;
        for (const SavedWord &word : pool) distinctTitles.insert(word.title);
        if (distinctTitles.size() < 2) {
            quizAnswer = {};
            quizClue->setText(QStringLiteral("Open or bookmark at least two different words first."));
            for (auto *button : quizButtons) button->hide();
            quizNext->setEnabled(false);
            return;
        }
        quizAnswer = pool.at(QRandomGenerator::global()->bounded(pool.size()));
        quizClue->setText(quizAnswer.clue);
        QVector<SavedWord> candidates;
        candidates.push_back(quizAnswer);
        QSet<QString> candidateTitles{quizAnswer.title};
        for (const SavedWord &word : shuffled(pool)) {
            if (candidateTitles.contains(word.title)) continue;
            candidateTitles.insert(word.title);
            candidates.push_back(word);
            if (candidates.size() == 4) break;
        }
        candidates = shuffled(candidates);
        for (int i = 0; i < quizButtons.size(); ++i) {
            auto *button = quizButtons[i];
            if (i >= candidates.size()) { button->hide(); continue; }
            button->show(); button->setEnabled(true); button->setText(QString(candidates[i].title).replace(QChar('&'), QStringLiteral("&&"))); button->setProperty("wordKey", candidates[i].key);
        }
        quizNext->setEnabled(false);
    };
    for (auto *button : quizButtons) connect(button, &QPushButton::clicked, &dialog, [&, button] {
        if (!button->isEnabled()) return;
        const bool correct = button->property("wordKey").toString() == quizAnswer.key;
        learning_.answer(quizAnswer.key, correct);
        ++quizTotal; if (correct) ++quizRight;
        quizScore->setText(QStringLiteral("%1 / %2 · %3 questions").arg(quizRight).arg(quizTotal).arg(learning_.settings().quizLength));
        for (auto *candidate : quizButtons) {
            candidate->setEnabled(false);
            if (candidate->property("wordKey").toString() == quizAnswer.key) candidate->setText(candidate->text() + QStringLiteral(" ✓"));
        }
        if (!correct) button->setText(button->text() + QStringLiteral(" ✗"));
        quizNext->setText(quizTotal >= learning_.settings().quizLength ? QStringLiteral("New round") : QStringLiteral("Next"));
        quizNext->setEnabled(true);
    });
    connect(quizNext, &QPushButton::clicked, &dialog, populateQuiz);
    populateQuiz();
    auto *cardPage = new QWidget(games);
    auto *cardLayout = new QVBoxLayout(cardPage);
    auto *cardTitle = new QLabel(cardPage);
    cardTitle->setTextFormat(Qt::PlainText);
    cardTitle->setWordWrap(true);
    QFont cardFont = cardTitle->font(); cardFont.setPointSize(26); cardFont.setBold(true); cardTitle->setFont(cardFont);
    auto *cardClue = new QLabel(QStringLiteral("Recall the definition, then reveal it."), cardPage);
    cardClue->setTextFormat(Qt::PlainText);
    cardClue->setWordWrap(true);
    auto *revealCard = new QPushButton(QStringLiteral("Reveal"), cardPage);
    auto *readCard = new QPushButton(QStringLiteral("Read entry"), cardPage);
    auto *cardGrades = new QWidget(cardPage);
    auto *gradeLayout = new QHBoxLayout(cardGrades); gradeLayout->setContentsMargins(0, 0, 0, 0);
    auto *again = new QPushButton(QStringLiteral("Again"), cardGrades);
    auto *gotIt = new QPushButton(QStringLiteral("Got it"), cardGrades);
    gradeLayout->addWidget(again); gradeLayout->addWidget(gotIt);
    cardLayout->addWidget(cardTitle);
    cardLayout->addWidget(cardClue, 1);
    cardLayout->addWidget(revealCard);
    cardLayout->addWidget(cardGrades);
    cardLayout->addWidget(readCard);
    games->addWidget(cardPage);

    SavedWord card;
    auto nextCard = [&] {
        if (pool.isEmpty()) { card = {}; cardTitle->setText(QStringLiteral("No words yet")); cardClue->setText(QStringLiteral("Open or bookmark words first.")); revealCard->setEnabled(false); readCard->setEnabled(false); cardGrades->hide(); return; }
        card = pool.at(QRandomGenerator::global()->bounded(pool.size()));
        cardTitle->setText(card.title);
        cardClue->setText(QStringLiteral("Recall the definition, then reveal it."));
        revealCard->setEnabled(true); revealCard->show(); cardGrades->hide();
        readCard->setEnabled(true);
    };
    connect(revealCard, &QPushButton::clicked, &dialog, [&] {
        const bool transferFocus = revealCard->hasFocus();
        const auto reason = dialog.testAttribute(Qt::WA_KeyboardFocusChange) ? Qt::ShortcutFocusReason : Qt::OtherFocusReason;
        cardClue->setText(card.clue); revealCard->hide(); cardGrades->show();
        if (transferFocus && again->isVisible() && again->isEnabled()) again->setFocus(reason);
    });
    const auto gradeCard = [&](QPushButton *grade, bool correct) {
        const bool transferFocus = grade->hasFocus();
        const auto reason = dialog.testAttribute(Qt::WA_KeyboardFocusChange) ? Qt::ShortcutFocusReason : Qt::OtherFocusReason;
        learning_.answer(card.key, correct);
        nextCard();
        // Only an activated grade returns focus; source refreshes must not steal it.
        if (transferFocus && revealCard->isVisible() && revealCard->isEnabled()) revealCard->setFocus(reason);
    };
    connect(again, &QPushButton::clicked, &dialog, [&] { gradeCard(again, false); });
    connect(gotIt, &QPushButton::clicked, &dialog, [&] { gradeCard(gotIt, true); });
    connect(readCard, &QPushButton::clicked, &dialog, [&] { if (!card.key.isEmpty()) { dialog.accept(); openSavedWord(card); } });
    nextCard();
    auto *scramblePage = new QWidget(games);
    auto *scrambleLayout = new QVBoxLayout(scramblePage);
    auto *scrambled = new QLabel(scramblePage);
    scrambled->setTextFormat(Qt::PlainText);
    scrambled->setWordWrap(true);
    QFont scrambleFont = scrambled->font(); scrambleFont.setPointSize(24); scrambleFont.setBold(true); scrambled->setFont(scrambleFont);
    auto *scrambleClue = new QLabel(scramblePage); scrambleClue->setWordWrap(true);
    scrambleClue->setTextFormat(Qt::PlainText);
    class ScrambleAnswerEdit final : public QLineEdit {
    public:
        using QLineEdit::QLineEdit;
    protected:
        void keyPressEvent(QKeyEvent *event) override {
            QLineEdit::keyPressEvent(event);
            // Return submits this answer. Keep it from activating the dialog's default Close button.
            if (event->key() == Qt::Key_Return || event->key() == Qt::Key_Enter) event->accept();
        }
    };
    auto *scrambleInput = new ScrambleAnswerEdit(scramblePage);
    scrambleInput->setPlaceholderText(QStringLiteral("Type the word"));
    scrambleInput->setAccessibleName(QStringLiteral("Unscramble answer"));
    auto *scrambleResult = new QLabel(scramblePage);
    scrambleResult->setTextFormat(Qt::PlainText);
    auto *scrambleCheck = new QPushButton(QStringLiteral("Check"), scramblePage);
    auto *scrambleNext = new QPushButton(QStringLiteral("Next"), scramblePage); scrambleNext->hide();
    scrambleLayout->addWidget(scrambled);
    scrambleLayout->addWidget(scrambleClue, 1);
    scrambleLayout->addWidget(scrambleInput);
    scrambleLayout->addWidget(scrambleResult);
    scrambleLayout->addWidget(scrambleCheck);
    scrambleLayout->addWidget(scrambleNext);
    games->addWidget(scramblePage);

    SavedWord scrambleWord;
    bool scrambleAnswered = false;
    const auto graphemes = [](const QString &text) {
        QStringList characters;
        QTextBoundaryFinder boundaries(QTextBoundaryFinder::Grapheme, text);
        int start = 0;
        for (int end = boundaries.toNextBoundary(); end >= 0; end = boundaries.toNextBoundary()) {
            characters.append(text.mid(start, end - start));
            start = end;
        }
        return characters;
    };
    auto nextScramble = [&] {
        QVector<SavedWord> words;
        for (const SavedWord &word : pool) if (graphemes(word.title).size() > 2) words.push_back(word);
        if (words.isEmpty()) {
            scrambleWord = {};
            scrambleAnswered = false;
            scrambled->setText(QStringLiteral("No longer words yet"));
            scrambleClue->setText(QStringLiteral("Open or save a word with at least three letters."));
            scrambleInput->clear();
            scrambleInput->setEnabled(false);
            scrambleResult->clear();
            scrambleCheck->setEnabled(false);
            scrambleCheck->show();
            scrambleNext->hide();
            return;
        }
        scrambleWord = words.at(QRandomGenerator::global()->bounded(words.size()));
        QStringList characters = graphemes(scrambleWord.title);
        for (qsizetype i = characters.size() - 1; i > 0; --i) characters.swapItemsAt(i, QRandomGenerator::global()->bounded(static_cast<int>(i + 1)));
        QString letters = characters.join(QString());
        if (letters == scrambleWord.title && characters.size() > 1) {
            std::rotate(characters.begin(), characters.begin() + 1, characters.end());
            letters = characters.join(QString());
        }
        scrambleAnswered = false;
        scrambleInput->setEnabled(true);
        scrambled->setText(letters); scrambleClue->setText(scrambleWord.clue); scrambleInput->clear(); scrambleResult->clear();
        scrambleCheck->show(); scrambleCheck->setEnabled(true); scrambleNext->hide();
    };
    auto checkScramble = [&] {
        if (scrambleWord.key.isEmpty() || scrambleAnswered) return;
        scrambleAnswered = true;
        const bool correct = scrambleInput->text().trimmed().normalized(QString::NormalizationForm_C)
            .compare(scrambleWord.title.normalized(QString::NormalizationForm_C), Qt::CaseInsensitive) == 0;
        learning_.answer(scrambleWord.key, correct);
        scrambleResult->setText(correct ? QStringLiteral("Correct.") : QStringLiteral("Answer: %1").arg(scrambleWord.title));
        scrambleCheck->hide(); scrambleNext->show();
    };
    connect(scrambleCheck, &QPushButton::clicked, &dialog, checkScramble);
    connect(scrambleInput, &QLineEdit::returnPressed, &dialog, checkScramble);
    connect(scrambleNext, &QPushButton::clicked, &dialog, nextScramble);
    nextScramble();

    connect(gamePicker, &QComboBox::currentIndexChanged, games, &QStackedWidget::setCurrentIndex);

    auto *settingsPage = new QWidget(tabs);
    auto *form = new QFormLayout(settingsPage);
    form->setRowWrapPolicy(QFormLayout::WrapLongRows);
    form->setFieldGrowthPolicy(QFormLayout::AllNonFixedFieldsGrow);
    auto *rememberHistory = new QCheckBox(settingsPage); rememberHistory->setChecked(learning_.settings().historyEnabled);
    auto *historyLimit = new QSpinBox(settingsPage); historyLimit->setRange(1, 500); historyLimit->setValue(learning_.settings().historyLimit);
    historyLimit->setObjectName(QStringLiteral("learningHistoryLimit"));
    auto *quizLength = new QSpinBox(settingsPage); quizLength->setRange(3, 50); quizLength->setValue(learning_.settings().quizLength);
    auto *randomPool = new QComboBox(settingsPage);
    randomPool->addItem(QStringLiteral("All dictionary words"), QStringLiteral("all"));
    randomPool->addItem(QStringLiteral("History"), QStringLiteral("history"));
    randomPool->addItem(QStringLiteral("Bookmarks"), QStringLiteral("bookmarks"));
    randomPool->setCurrentIndex(std::max(0, randomPool->findData(learning_.settings().randomPool)));
    auto *theme = new QComboBox(settingsPage);
    theme->addItem(QStringLiteral("System"), QStringLiteral("system")); theme->addItem(QStringLiteral("Light"), QStringLiteral("light")); theme->addItem(QStringLiteral("Dark"), QStringLiteral("dark"));
    theme->setCurrentIndex(std::max(0, theme->findData(learning_.settings().theme)));
    auto *collapsePronunciation = new QCheckBox(settingsPage);
    collapsePronunciation->setChecked(learning_.settings().collapsePronunciation);
    auto *collapseEtymology = new QCheckBox(settingsPage);
    collapseEtymology->setChecked(learning_.settings().collapseEtymology);
    auto *resetStudy = new QPushButton(QStringLiteral("Reset learning scores"), settingsPage);
    form->addRow(QStringLiteral("Remember viewed words"), rememberHistory);
    form->addRow(QStringLiteral("History limit"), historyLimit);
    form->addRow(QStringLiteral("Quiz length"), quizLength);
    form->addRow(QStringLiteral("Random word source"), randomPool);
    form->addRow(QStringLiteral("Theme"), theme);
    form->addRow(QStringLiteral("Fold pronunciation by default"), collapsePronunciation);
    form->addRow(QStringLiteral("Fold etymology by default"), collapseEtymology);
    form->addRow(resetStudy);
    addScrollablePage(settingsPage, QStringLiteral("Settings"), QStringLiteral("learningSettingsScroll"));

    connect(rememberHistory, &QCheckBox::toggled, &dialog, [this](bool value) { learning_.setHistoryEnabled(value); });
    connect(historyLimit, &QSpinBox::valueChanged, &dialog, [this](int value) { learning_.setHistoryLimit(value); });
    connect(quizLength, &QSpinBox::valueChanged, &dialog, [this](int value) { learning_.setQuizLength(value); });
    auto refreshPractice = [&] {
        pool = learningPool();
        poolStatus->setText((pool.size() == 1 ? QStringLiteral("%1 word ready · %2") : QStringLiteral("%1 words ready · %2")).arg(pool.size()).arg(randomPool->currentText()));
        quizRight = 0;
        quizTotal = 0;
        populateQuiz();
        nextCard();
        nextScramble();
    };
    connect(randomPool, &QComboBox::currentIndexChanged, &dialog, [&, randomPool](int) {
        learning_.setRandomPool(randomPool->currentData().toString());
        refreshPractice();
    });
    connect(tabs, &QTabWidget::currentChanged, &dialog, [&](int index) { if (index == 2) refreshPractice(); });
    connect(collapsePronunciation, &QCheckBox::toggled, &dialog, [this](bool value) { learning_.setCollapsePronunciation(value); resetFolding(); });
    connect(collapseEtymology, &QCheckBox::toggled, &dialog, [this](bool value) { learning_.setCollapseEtymology(value); resetFolding(); });
    connect(theme, &QComboBox::currentIndexChanged, &dialog, [&, theme](int) { learning_.setTheme(theme->currentData().toString()); applyTheme(); });
    connect(resetStudy, &QPushButton::clicked, &dialog, [&] {
        if (QMessageBox::question(&dialog, QStringLiteral("Reset learning scores?"), QStringLiteral("Remove all correct and incorrect answer counts?"), QMessageBox::Yes | QMessageBox::No, QMessageBox::No) == QMessageBox::Yes) learning_.clearStudy();
    });

    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Close, &dialog);
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    buttons->setObjectName(QStringLiteral("learningDialogButtons"));
    buttons->button(QDialogButtonBox::Close)->setDefault(true);
    layout->addWidget(buttons);
    refreshPractice();
    tabs->setCurrentIndex(std::clamp(tab, 0, tabs->count() - 1));
    const auto fitDialog = [&dialog](const QRect &available) {
        if (!available.isValid()) return;
        const QSize decoration = dialog.frameGeometry().size() - dialog.size();
        const QSize clientBounds(qMax(1, available.width() - qMax(0, decoration.width())),
                                 qMax(1, available.height() - qMax(0, decoration.height())));
        dialog.setMaximumSize(clientBounds);
        dialog.resize(dialog.size().boundedTo(clientBounds));
        const QRect frame = dialog.frameGeometry();
        const QPoint position(qBound(available.left(), frame.left(), qMax(available.left(), available.right() - frame.width() + 1)),
                              qBound(available.top(), frame.top(), qMax(available.top(), available.bottom() - frame.height() + 1)));
        dialog.move(dialog.pos() + position - frame.topLeft());
    };
    QMetaObject::Connection availableConnection, geometryConnection, screenConnection;
    const auto followScreen = [&dialog, &availableConnection, &geometryConnection, fitDialog](QScreen *screen) {
        QObject::disconnect(availableConnection);
        QObject::disconnect(geometryConnection);
        // A removed screen must not leave its old maximum in force.
        dialog.setMaximumSize(QWIDGETSIZE_MAX, QWIDGETSIZE_MAX);
        if (!screen) return;
        availableConnection = connect(screen, &QScreen::availableGeometryChanged, &dialog, fitDialog);
        geometryConnection = connect(screen, &QScreen::geometryChanged, &dialog,
            [current = QPointer<QScreen>(screen), fitDialog] {
                if (current) fitDialog(current->availableGeometry());
            });
        fitDialog(screen->availableGeometry());
    };
    auto disconnectGeometry = qScopeGuard([&] {
        QObject::disconnect(screenConnection);
        QObject::disconnect(availableConnection);
        QObject::disconnect(geometryConnection);
    });
    followScreen(dialog.screen());
    // The actual dialog window is known after show. Follow it when the window
    // moves to another monitor, releasing the old screen's geometry callbacks.
    QTimer::singleShot(0, &dialog, [&dialog, &screenConnection, followScreen] {
        if (auto *window = dialog.windowHandle()) {
            screenConnection = connect(window, &QWindow::screenChanged, &dialog, followScreen);
            followScreen(window->screen());
        }
    });
    dialog.exec();
}
