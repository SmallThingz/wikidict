// Included in MainWindowTest private scope. Assertion bodies are transferred
// from the qualified controls08 standalone harness; the stock test owns setup.
struct GdAttaCrossingControls {
static void check(bool value, const char *message) { if (!value) throw std::runtime_error(message); }
static QJsonObject readPinned(const QString &path, const QByteArray &sha) {
    QFile f(path); check(f.open(QIODevice::ReadOnly), "missing retained input"); const auto bytes=f.readAll();
    check(QCryptographicHash::hash(bytes,QCryptographicHash::Sha256).toHex()==sha,"retained input changed");
    QJsonParseError e; const auto d=QJsonDocument::fromJson(bytes,&e);
    check(e.error==QJsonParseError::NoError && d.isObject(),"invalid retained JSON"); return d.object();
}
static QVector<QTextTable *> tables(QTextDocument &d) {
    QVector<QTextTable *> out;
    const auto visit=[&](auto &&self,QTextFrame *f)->void { for (auto *child:f->childFrames()) {
        if (auto *t=qobject_cast<QTextTable *>(child)) out.append(t);
        self(self,child);
    }}; visit(visit,d.rootFrame()); return out;
}
// Coalesce only adjacent equal links; no span text, target, or cell is discarded.
static QJsonArray runs(QTextDocument &d,int first,int last) {
    QJsonArray out;
    for (auto b=d.findBlock(first);b.isValid() && b.position()<=last;b=b.next()) for(auto it=b.begin();!it.atEnd();++it) {
        const auto f=it.fragment(); if(!f.isValid())continue;
        const int a=qMax(first,f.position()),z=qMin(last,f.position()+f.length()); if(z<=a)continue;
        const auto text=f.text().mid(a-f.position(),z-a),href=f.charFormat().anchorHref();
        if(!out.isEmpty() && out.last().toObject().value("href")==href) {
            auto previous=out.last().toObject(); previous.insert("text",previous.value("text").toString()+text); out.replace(out.size()-1,previous);
        } else out.append(QJsonObject{{"text",text},{"href",href}});
    }
    return out;
}
static QJsonObject rectangle(QRectF r) { return {{"x",r.x()},{"y",r.y()},{"width",r.width()},{"height",r.height()}}; }
static QJsonObject oneTable(const QJsonObject &entry) {
    return entry.value("sections").toArray()[0].toObject().value("blocks").toArray()[0].toObject().value("table").toObject();
}
static void save(const QString &path,const QJsonObject &value) {
    QFile f(path);check(f.open(QIODevice::WriteOnly|QIODevice::NewOnly),"evidence output exists");
    const auto b=QJsonDocument(value).toJson(QJsonDocument::Indented);check(f.write(b)==b.size(),"short evidence write");
}
    static void normalize(MainWindow &w,const QJsonObject &source,QTextDocument &d,QVector<SemanticHtml::TableInfo> *recordsOut=nullptr) {
        QVector<SemanticHtml::TableInfo> records;int count=0;
        const auto html=SemanticHtml::prepareTables(w.tableHtml(source,0),records,count);
        d.setDefaultFont(w.reading_->document()->defaultFont()); d.setHtml(html);
        SemanticHtml::normalizeTables(&d,records,count);
        if(recordsOut)*recordsOut=records;
    }
    static void expectRefusal(MainWindow &w,const QJsonObject &source,int mutation) {
        QVector<SemanticHtml::TableInfo> records;int count=0;QTextDocument d;
        d.setHtml(SemanticHtml::prepareTables(w.tableHtml(source,0),records,count));
        if(mutation==0)d.documentLayout()->setProperty("_wikidictCrossingCellCapability",QVariant());
        else { auto p=records[0].value.value("crossing_cell").toObject();
            p.insert(mutation==1?"columns":"under_row",mutation==1?3:1);records[0].value.insert("crossing_cell",p); }
        bool refused=false;try {SemanticHtml::normalizeTables(&d,records,count);}catch(const std::exception &){refused=true;}
        check(refused,"unproved crossing accepted");
    }
    static QJsonArray genuine(MainWindow &w,const QJsonObject &entry) {
        const auto original=entry;const auto source=oneTable(entry); const auto rows=source.value("rows").toArray();
        const auto plan=TableCellLayers::interiorCrossing(source);check(bool(plan),"genuine crossing missing");
        check(plan->row==1 && plan->cell==0 && plan->column==5 && plan->columns==2
            && plan->storageColumns==1 && plan->starts[2].size()==6 && plan->starts[2][5]==8,"wrong used source positions");
        QJsonArray evidence;
        for(const int width:{580,900}) {
            QTextDocument d; d.setTextWidth(width); QVector<SemanticHtml::TableInfo> metadata;
            normalize(w,source,d,&metadata);auto native=tables(d);check(native.size()==1,"unexpected native table count");auto *t=native[0];
            check(t->rows()==3 && t->columns()==9,"source row/column count lost");
            const auto declarations=metadata[0].value.value("rows").toArray();
            check(declarations[0].toArray()[6].toObject().value("rowspan").toInt()==3
                && declarations[1].toArray()[0].toObject().value("colspan").toInt()==2,"declarations changed");
            auto *layout=qobject_cast<QTextDocumentLayout *>(d.documentLayout());check(layout,"wrong document layout");
            layout->documentSize();check(layout->wikidictParagraphBoxLayoutError()==0,"paired layout refusal");
            QJsonArray owners;int links=0;
            for(int r=0;r<rows.size();++r) {
                const auto cells=rows[r].toObject().value("cells").toArray();
                for(int c=0;c<cells.size();++c) {
                    const auto expected=cells[c].toObject();const auto cell=t->cellAt(r,plan->starts[r][c]);
                    check(cell.row()==r && cell.column()==plan->starts[r][c],"distinct cell ownership lost");
                    QTextDocument standalone;standalone.setHtml(w.spansHtml(expected.value("spans").toArray()));
                    check(runs(d,cell.firstPosition(),cell.lastPosition())==runs(standalone,0,standalone.characterCount()-1),"cell content or link order changed");
                    owners.append(QJsonObject{{"source_row",r},{"source_cell",c},{"column",cell.column()},
                        {"bounds",rectangle(layout->tableCellBoundingRect(t,cell))},{"runs",runs(d,cell.firstPosition(),cell.lastPosition())}});
                    for(const auto &span:expected.value("spans").toArray()) if(span.toObject().value("kind")==QStringLiteral("link"))++links;
                }
            }
            check(links==30,"authentic link inventory changed");
            const auto vertical=t->cellAt(0,6),horizontal=t->cellAt(1,5);
            const auto back=layout->tableCellBoundingRect(t,vertical),front=layout->tableCellBoundingRect(t,horizontal);
            const auto overlap=front.intersected(back);
            check(vertical.rowSpan()==3 && vertical.columnSpan()==1 && horizontal.rowSpan()==1
                && horizontal.columnSpan()==1,"native storage alias changed");
            check(overlap.width()>0 && overlap.height()>0 && qAbs(overlap.width()-back.width())<1
                && qAbs(front.right()-back.right())<1,"authored overlap geometry lost");
            // Sample actual laid-out glyph positions, including links in the
            // extension over the vertical owner. ExactHit must select that run.
            int checkedLinks=0,extensionHits=0;
            for(auto b=d.begin();b.isValid();b=b.next()) for(auto it=b.begin();!it.atEnd();++it) {
                const auto f=it.fragment();const auto href=f.charFormat().anchorHref();if(href.isEmpty())continue;
                bool hit=false,extension=false;const auto blockRect=layout->blockBoundingRect(b);
                for(int p=f.position();p<f.position()+f.length();++p) {
                    const int local=p-b.position();const auto line=b.layout()->lineForTextPosition(local);if(!line.isValid())continue;
                    const qreal x1=line.cursorToX(local),x2=line.cursorToX(local+1);if(qAbs(x2-x1)<0.1)continue;
                    const QPointF point(blockRect.left()+(x1+x2)/2,blockRect.top()+line.y()+line.height()/2);
                    if(layout->anchorAt(point)==href){hit=true;extension|=overlap.contains(point);}
                }
                check(hit,"authentic link not reachable by exact glyph hit");++checkedLinks;if(extension)++extensionHits;
            }
            check(checkedLinks>=30 && extensionHits>0,"crossing link hit coverage missing");
            evidence.append(QJsonObject{{"width",width},{"owners",owners},{"vertical",rectangle(back)},
                {"horizontal",rectangle(front)},{"overlap",rectangle(overlap)},
                {"checked_link_runs",checkedLinks},{"extension_link_runs",extensionHits}});
        }
        check(entry==original,"input entry mutated");return evidence;
    }
    static QJsonObject fullOwners(MainWindow &w,const QJsonObject &entry) {
        QVector<QJsonObject> sources;
        const auto collect=[&](auto &&self,const QJsonValue &v)->void {
            if(v.isArray()){for(const auto &x:v.toArray())self(self,x);return;}
            if(!v.isObject())return;
            const auto object=v.toObject();
            if(object.value("rows").isArray() && TableCellLayers::interiorCrossing(object))sources.append(object);
            for(auto it=object.begin();it!=object.end();++it)self(self,it.value());
        };collect(collect,entry);check(sources.size()==1,"full entry source crossing inventory changed");
        const auto source=sources[0];const auto plan=TableCellLayers::interiorCrossing(source);check(bool(plan),"missing full plan");
        const auto rows=source.value("rows").toArray();check(rows.size()==36 && plan->row==3 && plan->underRow==2,"wrong original table");
        auto &d=*w.reading_->document();QTextTable *t=nullptr;
        for(auto *candidate:tables(d))if(candidate->format().hasProperty(QTextFormat::UserProperty+0x59a0)) {
            check(!t,"duplicate full-entry crossing owner");t=candidate;
        }
        check(t && t->rows()==36,"missing full native table");
        QJsonArray evidence;int originalLinks=0;
        for(const int row:{2,3,4,35}) {
            const auto cells=rows[row].toObject().value("cells").toArray();QVector<int> identities;
            for(int ordinal=0;ordinal<cells.size();++ordinal) {
                const auto sourceCell=cells[ordinal].toObject();const auto cell=t->cellAt(row,plan->starts[row][ordinal]);
                check(cell.row()==row && cell.column()==plan->starts[row][ordinal]
                    && !identities.contains(cell.firstPosition()),"full original owners coalesced");identities.append(cell.firstPosition());
                QTextDocument expected;expected.setHtml(w.spansHtml(sourceCell.value("spans").toArray()));
                check(runs(d,cell.firstPosition(),cell.lastPosition())==runs(expected,0,expected.characterCount()-1),"full original content/target changed");
                evidence.append(QJsonObject{{"row",row},{"cell",ordinal},{"column",cell.column()},
                    {"first",cell.firstPosition()},{"last",cell.lastPosition()},{"runs",runs(d,cell.firstPosition(),cell.lastPosition())}});
                if(row!=35)for(const auto &span:sourceCell.value("spans").toArray())
                    if(span.toObject().value("kind")==QStringLiteral("link"))++originalLinks;
            }
            if(row==4)check(identities.size()==6,"full progressive final row lost a cell");
            if(row==35)check(identities.size()==2,"full table final row lost a cell");
        }
        check(originalLinks==30,"full original thirty-link inventory changed");
        return {{"owners",evidence},{"original_target_occurrences",originalLinks}};
    }
public:
    static QJsonObject run(const QJsonObject &entry,const QJsonObject &full,const QJsonObject &tail) {
        QSettings().clear();QSettings().setValue("media/allowImages",false);QSettings().setValue("media/allowAudio",false);
        MainWindow w{QString()};w.resize(640,650);w.show();QElapsedTimer timer;timer.start();
        while(w.isLoading() && timer.elapsed()<30000){QCoreApplication::processEvents();QThread::msleep(10);}check(!w.isLoading(),"startup timeout");
        w.readingPaneAction_->trigger();QCoreApplication::processEvents();
        QJsonObject result{{"genuine_three_rows",genuine(w,entry)}};
        const QString evidence; // Ordinary QtTest runs do not write external evidence files.
        if (!evidence.isEmpty()) save(evidence+"/genuine.json",result);std::puts("GD_ATTA_GENUINE_30_TARGETS_TWO_WIDTHS_PASS");std::fflush(stdout);
        const auto source=oneTable(entry);for(int i=0;i<3;++i)expectRefusal(w,source,i);
        result.insert("proof_refusals",3);
        if (!evidence.isEmpty()) save(evidence+"/proof-refusals.json",result);std::puts("GD_ATTA_METADATA_REFUSALS_PASS");std::fflush(stdout);
        {
            QTextDocument unbounded;normalize(w,source,unbounded);
            auto *layout=qobject_cast<QTextDocumentLayout *>(unbounded.documentLayout());layout->documentSize();
            result.insert("unbounded_fixture_diagnostic",QJsonObject{{"text_width",unbounded.textWidth()},
                {"page_height",unbounded.pageSize().height()},{"layout_error",layout->wikidictParagraphBoxLayoutError()},
                {"error_position",layout->wikidictParagraphBoxLayoutErrorPosition()}});
            if (!evidence.isEmpty()) save(evidence+"/fixture-diagnostic.json",result);
            std::printf("GD_ATTA_UNBOUNDED_FIXTURE width=%g error=%d position=%d\n",unbounded.textWidth(),layout->wikidictParagraphBoxLayoutError(),layout->wikidictParagraphBoxLayoutErrorPosition());std::fflush(stdout);
        }
        for(int mutation=0;mutation<3;++mutation){
            QTextDocument d;d.setTextWidth(580);normalize(w,source,d);auto *t=tables(d)[0];auto *layout=qobject_cast<QTextDocumentLayout *>(d.documentLayout());
            layout->documentSize();check(layout->wikidictParagraphBoxLayoutError()==0,"control positive layout missing");
            if(mutation<2){auto f=t->format();if(mutation==0)f.clearProperty(QTextFormat::UserProperty+0x59a0);
                else {auto p=f.property(QTextFormat::UserProperty+0x59a0).toMap();p.insert("columns",3);f.setProperty(QTextFormat::UserProperty+0x59a0,p);}t->setFormat(f);}
            else {auto cell=t->cellAt(1,5);auto f=cell.format();f.setProperty(QTextFormat::UserProperty+0x59a1,-1);cell.setFormat(f);}
            d.markContentsDirty(0,d.characterCount());layout->documentSize();check(layout->wikidictParagraphBoxLayoutError()!=0,"altered native proof accepted");
        }
        result.insert("native_proof_refusals",3);
        if (!evidence.isEmpty()) save(evidence+"/native-proof-refusals.json",result);std::puts("GD_ATTA_NATIVE_PROOF_REFUSALS_PASS");std::fflush(stdout);
        // Actual retained last four rows include the unrelated declared100x100
        // cell. The interior crossing route must not claim or alter this shape.
        check(!TableCellLayers::interiorCrossing(oneTable(tail)),"unrelated tail claimed");
        QJsonArray fullEvidence;
        for(const auto &input:{tail,full})for(const int width:{640,1120}){
            const auto original=input;w.resize(width,650);w.currentEntry_=input;w.media_->setEntry(input);w.collapsedSections_.clear();
            check(w.refreshReading(),"ordinary complete-entry composition failed");
            auto *d=w.reading_->document();d->documentLayout()->documentSize();
            check(d->documentLayout()->property("_wikidictParagraphBoxLayoutError").toInt()==0,"complete-entry layout refusal");
            check(w.currentEntry_==original && w.currentEntry_.value("organization")==original.value("organization"),"entry or organization changed");
            check(d->toPlainText().contains(QString::fromUtf8("buithi")),"authentic final row disappeared");
            if(input==full){auto owners=fullOwners(w,input);owners.insert("width",width);fullEvidence.append(owners);}
        }
        result.insert("complete_original_owners",fullEvidence);
        result.insert("complete_entry_and_unrelated_tail",true);
        result.insert("status","ALL_CONTROLS_PASS");return result;
    }
};
