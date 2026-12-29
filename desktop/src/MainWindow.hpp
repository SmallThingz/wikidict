#pragma once
#include "DictApi.hpp"
#include "LearningStore.hpp"
#include <QMainWindow>
#include <QJsonObject>
#include <memory>

namespace smallthingz { class DesktopUi; class Pane; }
class QLineEdit;
class QComboBox;
class QListWidget;
class QTextBrowser;
class QSplitter;
class QPushButton;
class QLabel;

class MainWindow final : public QMainWindow {
public:
    MainWindow(smallthingz::DesktopUi &, QString root, QString word);
    ~MainWindow() override;
    bool isLoading() const { return loading_; }
private:
    void applyTheme();
    void chooseRoot();
    void load(QString root, QString language, QString word = {});
    void search(bool more = false);
    void open(QString title = {}, bool visit = true);
    void render();
    void showLearningDialog(int);
    void openSavedWord(SavedWord);
    void resetFolding();
    void updateActions();
    QVector<SavedWord> learningPool() const { return learning_.pool(sampleWords_); }
    smallthingz::DesktopUi &desktop_;
    LearningStore learning_;
    QVector<SavedWord> sampleWords_;
    std::shared_ptr<DictApi> api_;
    QString root_;
    QJsonObject currentEntry_;
    SavedWord current_;
    QStringList visits_;
    int visit_ = -1;
    QSet<int> folded_;
    bool loading_ = false;
    QSplitter *split_;
    QComboBox *language_;
    QLineEdit *search_;
    QListWidget *results_;
    QTextBrowser *reader_;
    smallthingz::Pane *page_;
    QPushButton *more_;
    QLabel *count_;
    QAction *library_, *back_, *forward_, *random_, *bookmark_;
};
