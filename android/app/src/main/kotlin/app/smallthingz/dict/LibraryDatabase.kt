package app.smallthingz.dict

import android.content.Context
import android.icu.lang.UCharacter
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

internal fun foldSearchKey(value: String): String = UCharacter.foldCase(value, true)

/** Exclusive upper bound in SQLite BINARY order for a valid Unicode prefix. */
internal fun searchPrefixUpperBound(prefix: String): String? {
    var end = prefix.length
    while (end > 0) {
        val scalar = Character.codePointBefore(prefix, end)
        val start = end - Character.charCount(scalar)
        if (scalar < 0x10ffff) {
            val next = if (scalar == 0xd7ff) 0xe000 else scalar + 1
            return prefix.substring(0, start) + String(Character.toChars(next))
        }
        end = start
    }
    // Empty and all-maximum-scalar prefixes have no finite exclusive upper bound.
    return null
}

internal class LibraryDatabase(context: Context, name: String = "library.db") : SQLiteOpenHelper(context, name, null, 4) {
    override fun onOpen(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE IF NOT EXISTS section_choices(id TEXT PRIMARY KEY,mask INTEGER NOT NULL,source TEXT,header BLOB)")
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE dictionaries(id TEXT PRIMARY KEY,language TEXT,code TEXT,kind TEXT,count INTEGER,bytes INTEGER,edition TEXT NOT NULL DEFAULT '')")
        db.execSQL("CREATE TABLE words(dictionary TEXT,title TEXT,normalized TEXT,payload INTEGER,length INTEGER,record_key TEXT NOT NULL,source_kind TEXT NOT NULL)")
        db.execSQL("CREATE INDEX word_lookup ON words(normalized,title)")
        db.execSQL("CREATE INDEX word_dictionary ON words(dictionary)")
        finishSchema(db)
        createEmptyEditionSchema(db)
    }
    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) =
        error("Unsupported alpha dictionary database")
    private fun finishSchema(db: SQLiteDatabase) {
        db.execSQL("CREATE UNIQUE INDEX scoped_dictionary ON dictionaries(edition,kind,language) WHERE edition<>''")
        db.execSQL("CREATE INDEX word_record ON words(dictionary,record_key)")
        db.execSQL("""CREATE VIEW word_choices AS
            SELECT w.dictionary,w.title,w.normalized,w.payload,w.length,w.record_key,d.kind,d.language,d.edition,
                   NULL AS context_dictionary,w.rowid AS wordid
              FROM words w JOIN dictionaries d ON d.id=w.dictionary""")
    }
}
