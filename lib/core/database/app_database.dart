import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'n5_seed_data.dart';

part 'app_database.g.dart';

// ── Tables ────────────────────────────────────────────────────────────────────

/// All N5 (and future N4–N1) vocabulary entries.
class Vocabularies extends Table {
  TextColumn get id => text()(); // e.g. 'n5_0001'
  TextColumn get kanji => text().nullable()();
  TextColumn get hiragana => text()();
  TextColumn get romaji => text().nullable()();
  TextColumn get meaning => text()();
  TextColumn get wordType => text()();
  TextColumn get verbGroup => text().nullable()();
  TextColumn get exampleJp => text().nullable()();
  TextColumn get exampleId => text().nullable()();
  TextColumn get audioPath => text().nullable()();
  TextColumn get jlptLevel => text()(); // 'N5', 'N4', …
  BoolColumn get isFavorite => boolean().withDefault(const Constant(false))();
  IntColumn get levelNumber => integer().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Per-vocabulary, per-direction learning progress.
///
/// [direction] is either [LearningDirection.jaToId] or [LearningDirection.idToJa].
/// Japanese → Indonesian and Indonesian → Japanese are tracked separately
/// because a learner may recognise a word but not be able to recall it.
class LearningProgresses extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get vocabularyId => text().references(Vocabularies, #id)();
  TextColumn get direction => text()(); // 'ja_to_id' | 'id_to_ja'
  TextColumn get status => text().withDefault(const Constant('new'))();
  IntColumn get repetitions => integer().withDefault(const Constant(0))();
  IntColumn get correctCount => integer().withDefault(const Constant(0))();
  IntColumn get wrongCount => integer().withDefault(const Constant(0))();
  TextColumn get nextReviewAt => text().nullable()(); // ISO-8601 string
  TextColumn get lastReviewedAt => text().nullable()(); // ISO-8601 string
}

/// Individual quiz / flashcard answer attempts.
class QuizAttempts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get vocabularyId => text().references(Vocabularies, #id)();
  TextColumn get questionType => text()(); // 'multiple_choice' | 'typing' | …
  TextColumn get userAnswer => text()();
  BoolColumn get isCorrect => boolean()();
  TextColumn get attemptedAt => text()(); // ISO-8601 string
}

/// Aggregated learning activity per calendar day.
class DailyActivities extends Table {
  TextColumn get date => text()(); // e.g. '2026-11-08'
  IntColumn get wordsStudied => integer().withDefault(const Constant(0))();
  IntColumn get correctAnswers => integer().withDefault(const Constant(0))();
  IntColumn get wrongAnswers => integer().withDefault(const Constant(0))();
  IntColumn get studyDurationSeconds =>
      integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {date};
}

// /// Tracks learner progression along category-based levels ('verb' or 'adjective').
// class LevelProgresses extends Table {
//   IntColumn get id => integer().autoIncrement()();
//   TextColumn get category => text()(); // 'verb' | 'adjective'
//   IntColumn get levelNumber => integer()();
//   TextColumn get status => text().withDefault(
//     const Constant('locked'),
//   )(); // 'locked' | 'unlocked' | 'completed'
//   IntColumn get completionCount => integer().withDefault(const Constant(0))();
// }

/// Tracks learner progression along category-based levels ('verb' or 'adjective').
class LevelProgresses extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get category => text()(); // 'verb' | 'adjective'
  IntColumn get levelNumber => integer()();
  TextColumn get status =>
      text().withDefault(const Constant('locked'))(); // 'locked' | 'unlocked' | 'completed'
  IntColumn get completionCount => integer().withDefault(const Constant(0))();
}

// ── Database ──────────────────────────────────────────────────────────────────

@DriftDatabase(
  tables: [
    Vocabularies,
    LearningProgresses,
    QuizAttempts,
    DailyActivities,
    LevelProgresses,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(_openConnection());

  @override
  int get schemaVersion => 4;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      final imported = await loadOpenJlptVocabularies();
      await batch((b) {
        b.insertAll(vocabularies, imported);
      });
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await _syncVocabularyFromOpenJlpt();
      }
      if (from < 3) {
        await _syncVocabularyFromOpenJlpt();
      }
      if (from < 4) {
        await m.addColumn(vocabularies, vocabularies.levelNumber);
        await m.createTable(levelProgresses);
      }
    },
    beforeOpen: (details) async {
      final existing = await select(vocabularies).get();
      if (existing.isEmpty || existing.any((v) => v.id.startsWith('n5_'))) {
        await _syncVocabularyFromOpenJlpt();
      }
    },
  );

  Future<void> _syncVocabularyFromOpenJlpt() async {
    final imported = await loadOpenJlptVocabularies();
    final importedByReading = {
      for (final vocabulary in imported) vocabulary.hiragana.value: vocabulary,
    };
    final existing = await select(vocabularies).get();
    final oldVocabulary = existing.where((v) => v.id.startsWith('n5_'));
    final existingIds = existing.map((v) => v.id).toSet();
    final missing = imported
        .where((vocabulary) => !existingIds.contains(vocabulary.id.value))
        .toList();

    if (missing.isNotEmpty) {
      await batch((b) => b.insertAll(vocabularies, missing));
    }

    // Refresh imported fields for existing rows as the bundled translation
    // mapping may have changed. Favorites and learning tables are preserved.
    for (final vocabulary in imported) {
      if (existingIds.contains(vocabulary.id.value)) {
        await (update(vocabularies)
              ..where((row) => row.id.equals(vocabulary.id.value)))
            .write(vocabulary);
      }
    }

    for (final old in oldVocabulary) {
      final replacement = importedByReading[old.hiragana];
      if (replacement == null) continue;
      if (replacement.id.value == old.id) continue;

      await (update(learningProgresses)
            ..where((row) => row.vocabularyId.equals(old.id)))
          .write(LearningProgressesCompanion(vocabularyId: replacement.id));
      await (update(quizAttempts)
            ..where((row) => row.vocabularyId.equals(old.id)))
          .write(QuizAttemptsCompanion(vocabularyId: replacement.id));
      if (old.isFavorite) {
        await (update(vocabularies)
              ..where((row) => row.id.equals(replacement.id.value)))
            .write(const VocabulariesCompanion(isFavorite: Value(true)));
      }
      await (delete(vocabularies)..where((row) => row.id.equals(old.id))).go();
    }
  }
}

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    final dbFolder = await getApplicationSupportDirectory();
    if (!await dbFolder.exists()) {
      await dbFolder.create(recursive: true);
    }
    final file = File(p.join(dbFolder.path, 'kotobaflow.db'));
    return NativeDatabase.createInBackground(file);
  });
}

// ── Riverpod Provider ─────────────────────────────────────────────────────────

/// Global database provider. Dispose closes the database connection.
final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(() => db.close());
  return db;
});
