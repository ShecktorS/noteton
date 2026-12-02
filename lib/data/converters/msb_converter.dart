/// Converter `.msb` (backup MobileSheets) → `.ntb` (backup Noteton v3).
///
/// Differenze rispetto al converter standalone msb2ntb_app:
/// - Mappa **Composer + Artists** entrambi su composers Noteton (MS distingue
///   classico/pop, Noteton no).
/// - Estrae **Setlists + SetlistSong** in items con position derivata
///   dall'ordine SetlistSong.Id.
/// - Estrae **Collections + CollectionSong** in songIds.
/// - Estrae **Key + KeySongs** mappando il nome chiave in formato Noteton.
/// - Estrae **Genres + GenresSongs** in `period`.
/// - Estrae **Tempos** primario per ogni song in `bpm`.
/// - Output `backup.json` schema v3 compatibile con `BackupRepository.importBackup`.
/// - I PDF vengono abbinati ai brani tramite l'Id scritto nel blob accanto a
///   ogni file (formato .msb documentato dall'autore di MobileSheets), non
///   in base all'ordine: un file mancante non sposta più i titoli.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Modelli
// ─────────────────────────────────────────────────────────────────────────────

class _MsbSongRow {
  final int id;
  final int fileId;
  final String title;
  final String? composerName;
  final String? keySignature;
  final String? period;
  final int? bpm;
  final int lastPage;
  final int totalPages;
  final int fileSize;
  final String originalPath;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  // Riempiti dopo l'estrazione PDF
  Uint8List? pdfBytes;
  String? pdfSha256;
  String? storedFilename; // UUID.pdf o nome safe

  _MsbSongRow({
    required this.id,
    this.fileId = 0,
    required this.title,
    this.composerName,
    this.keySignature,
    this.period,
    this.bpm,
    required this.lastPage,
    required this.totalPages,
    required this.fileSize,
    required this.originalPath,
    this.createdAt,
    this.updatedAt,
  });

  bool get isPdf => originalPath.toLowerCase().endsWith('.pdf');

  /// Copia con id e titolo diversi: per i brani MobileSheets composti da
  /// più PDF, ogni file oltre il primo diventa un brano Noteton a sé.
  _MsbSongRow asPart({required int id, required String title}) => _MsbSongRow(
        id: id,
        fileId: fileId,
        title: title,
        composerName: composerName,
        keySignature: keySignature,
        period: period,
        bpm: bpm,
        lastPage: 0,
        totalPages: totalPages,
        fileSize: fileSize,
        originalPath: originalPath,
        createdAt: createdAt,
        updatedAt: updatedAt,
      );
}

class _MsbSetlistRow {
  final int id;
  final String name;
  final List<int> songIds; // in ordine
  _MsbSetlistRow(this.id, this.name, this.songIds);
}

class _MsbCollectionRow {
  final int id;
  final String name;
  final List<int> songIds;
  _MsbCollectionRow(this.id, this.name, this.songIds);
}

/// Risultato dell'intera conversione.
class MsbConversionResult {
  final String ntbPath;
  final int songsImported;
  final int setlistsImported;
  final int collectionsImported;
  final List<String> warnings;

  const MsbConversionResult({
    required this.ntbPath,
    required this.songsImported,
    required this.setlistsImported,
    required this.collectionsImported,
    required this.warnings,
  });
}

class MsbConversionException implements Exception {
  final String message;
  const MsbConversionException(this.message);
  @override
  String toString() => 'MsbConversionException: $message';
}

// ─────────────────────────────────────────────────────────────────────────────
// Costanti
// ─────────────────────────────────────────────────────────────────────────────

final _sqliteMagic = Uint8List.fromList([
  0x53,
  0x51,
  0x4c,
  0x69,
  0x74,
  0x65,
  0x20,
  0x66,
  0x6f,
  0x72,
  0x6d,
  0x61,
  0x74,
  0x20,
  0x33,
  0x00,
]);
final _pdfMagic = Uint8List.fromList([0x25, 0x50, 0x44, 0x46, 0x2d]); // "%PDF-"
final _pdfEof = Uint8List.fromList([0x25, 0x25, 0x45, 0x4f, 0x46]); // "%%EOF"

/// Formato dei file dopo il database (documentato dall'autore di
/// MobileSheets per il tool msb_unpack): per ogni brano
///   8 byte magic `11deda2c5161659c`
///   8 byte Id del brano (Songs.Id)
///   per ogni file del brano (Files in ordine di Id, poi AudioFiles):
///     8 byte lunghezza (0 = file non incluso o duplicato) + i dati
/// e infine 8 byte `ff…ff` come fine file. Tutti gli interi sono big-endian.
final _entryMagic =
    Uint8List.fromList([0x11, 0xde, 0xda, 0x2c, 0x51, 0x61, 0x65, 0x9c]);
final _eofSentinel = Uint8List.fromList(List.filled(8, 0xff));

/// Trova l'ultima occorrenza di [pattern] in [data] entro `[start, end)`.
/// Ritorna -1 se non trovata.
int _findLastSequence(Uint8List data, Uint8List pattern, int start, int end) {
  final pLen = pattern.length;
  final searchEnd = end > data.length ? data.length : end;
  if (searchEnd - start < pLen) return -1;
  int last = -1;
  int pos = start;
  while (pos <= searchEnd - pLen) {
    final found = _findSequence(data, pattern, start: pos);
    if (found < 0 || found + pLen > searchEnd) break;
    last = found;
    pos = found + pLen;
  }
  return last;
}

int _findSequence(Uint8List data, Uint8List pattern, {int start = 0}) {
  final pLen = pattern.length;
  final dLen = data.length;
  outer:
  for (var i = start; i <= dLen - pLen; i++) {
    for (var j = 0; j < pLen; j++) {
      if (data[i + j] != pattern[j]) continue outer;
    }
    return i;
  }
  return -1;
}

/// Verifica che a [offset] ci sia un VERO header PDF della forma
/// `%PDF-N.M\n` o `%PDF-N.M\r` (N in {1,2}, M cifra), seguito da newline.
/// Esclude falsi positivi: i 5 byte `%PDF-` capitati per caso nei bytes
/// binari delle annotazioni MobileSheets, anche se per caso seguiti da
/// "N.M".
bool _isValidPdfHeader(Uint8List data, int offset) {
  if (offset + 9 > data.length) return false;
  // %PDF- già verificato dal caller; controlla la versione + terminatore.
  final majorByte = data[offset + 5];
  if (majorByte != 0x31 && majorByte != 0x32) return false; // '1' o '2'
  if (data[offset + 6] != 0x2E) return false; // '.'
  final minorByte = data[offset + 7];
  if (minorByte < 0x30 || minorByte > 0x39) return false; // '0'-'9'
  final terminator = data[offset + 8];
  // Newline (LF o CR) è obbligatorio dopo l'header in PDF spec.
  return terminator == 0x0A || terminator == 0x0D;
}

/// Trova il prossimo VERO header PDF (con versione valida) a partire da [start].
int _findNextValidPdfHeader(Uint8List data, int start) {
  var pos = start;
  while (true) {
    final found = _findSequence(data, _pdfMagic, start: pos);
    if (found < 0) return -1;
    if (_isValidPdfHeader(data, found)) return found;
    pos = found + _pdfMagic.length;
  }
}

/// Legge un intero big-endian a 64 bit (come `DataOutputStream.writeLong`
/// di Java). Usa due letture a 32 bit per non dipendere da `getUint64`.
int _readU64(Uint8List data, int offset) {
  final bd = ByteData.sublistView(data, offset, offset + 8);
  return (bd.getUint32(0) * 0x100000000) + bd.getUint32(4);
}

bool _bytesAt(Uint8List data, int offset, Uint8List pattern) {
  if (offset < 0 || offset + pattern.length > data.length) return false;
  for (var i = 0; i < pattern.length; i++) {
    if (data[offset + i] != pattern[i]) return false;
  }
  return true;
}

(Uint8List, int) _extractSqliteBytes(Uint8List data) {
  final start = _findSequence(data, _sqliteMagic);
  if (start < 0) {
    throw const MsbConversionException(
        'Nessun header SQLite trovato — file non è un backup MobileSheets valido.');
  }
  int pageSize = (data[start + 16] << 8) | data[start + 17];
  if (pageSize == 1) pageSize = 65536;
  final pageCount = (data[start + 28] << 24) |
      (data[start + 29] << 16) |
      (data[start + 30] << 8) |
      data[start + 31];
  if (pageCount == 0) {
    throw const MsbConversionException(
        'Header SQLite riporta 0 pagine — backup non leggibile.');
  }
  var size = pageSize * pageCount;
  // Nel formato .msb il database è preceduto dalla sua lunghezza (8 byte).
  // Se c'è ed è coerente, è più affidabile del calcolo pagine × dimensione.
  if (start >= 8) {
    final declared = _readU64(data, start - 8);
    if (declared >= size && start + declared <= data.length) size = declared;
  }
  final end = start + size;
  if (end > data.length) {
    throw const MsbConversionException(
        'DB SQLite eccede la lunghezza del file — backup troncato.');
  }
  return (Uint8List.sublistView(data, start, end), end);
}

// ─────────────────────────────────────────────────────────────────────────────
// Mapping nomi chiave MobileSheets → formato Noteton
// ─────────────────────────────────────────────────────────────────────────────

/// MobileSheets memorizza tonalità come stringhe libere (es. "C major",
/// "A minor", "Cm", "F#"). Converte nei nostri 26 valori canonici Noteton.
String? _normalizeKey(String? raw) {
  if (raw == null) return null;
  final s = raw.trim();
  if (s.isEmpty) return null;

  // Già in formato Noteton?
  const valid = {
    'C',
    'C#',
    'Db',
    'D',
    'Eb',
    'E',
    'F',
    'F#',
    'Gb',
    'G',
    'Ab',
    'A',
    'Bb',
    'B',
    'Cm',
    'C#m',
    'Dm',
    'Ebm',
    'Em',
    'Fm',
    'F#m',
    'Gm',
    'Abm',
    'Am',
    'Bbm',
    'Bm',
  };
  if (valid.contains(s)) return s;

  // Pattern "X major", "X minor"
  final low = s.toLowerCase();
  String? note;
  bool isMinor = false;

  // Estrazione nota base
  final noteMatch = RegExp(r'^([a-g])([#♯b♭]?)').firstMatch(low);
  if (noteMatch == null) return null;
  final noteName = noteMatch.group(1)!.toUpperCase();
  final accidental = noteMatch.group(2) ?? '';
  if (accidental == '#' || accidental == '♯') {
    note = '$noteName#';
  } else if (accidental == 'b' || accidental == '♭') {
    note = '${noteName}b';
  } else {
    note = noteName;
  }

  if (low.contains('minor') || low.contains('min ') || low.endsWith('m')) {
    isMinor = true;
  }

  final result = isMinor ? '${note}m' : note;
  return valid.contains(result) ? result : null;
}

DateTime? _epochMsToDateTime(int? epochMs) {
  if (epochMs == null || epochMs <= 0) return null;
  return DateTime.fromMillisecondsSinceEpoch(epochMs).toUtc();
}

// ─────────────────────────────────────────────────────────────────────────────
// Query SQLite
// ─────────────────────────────────────────────────────────────────────────────

/// Una riga per ogni file (`Files`) di ogni brano, in ordine di `Files.Id`.
/// Include anche i file non PDF (immagini, ChordPro, segnaposto): servono
/// per allineare le voci del blob, che contengono tutti i file del brano.
Future<List<_MsbSongRow>> _querySongs(Database db) async {
  // composerName: prima Composer, poi Artist (semantica MS: classico vs pop).
  // keySignature: dalla tabella Key tramite KeySongs.
  // period: dalla tabella Genres tramite GenresSongs (primo).
  // bpm: Tempos primario.
  final rows = await db.rawQuery('''
    SELECT
      s.Id        AS song_id,
      s.Title     AS title,
      s.LastPage  AS last_page,
      s.CreationDate AS creation_date,
      f.Id        AS file_id,
      s.LastModified AS last_modified,
      f.Path      AS path,
      f.FileSize  AS file_size,
      f.SourceFilePageCount AS total_pages,
      COALESCE(
        (SELECT c.Name FROM Composer c
         JOIN ComposerSongs cs ON cs.ComposerId = c.Id
         WHERE cs.SongId = s.Id ORDER BY cs.Id LIMIT 1),
        (SELECT a.Name FROM Artists a
         JOIN ArtistsSongs ars ON ars.ArtistId = a.Id
         WHERE ars.SongId = s.Id ORDER BY ars.Id LIMIT 1)
      ) AS composer_name,
      (SELECT k.Name FROM Key k
        JOIN KeySongs ks ON ks.KeyId = k.Id
        WHERE ks.SongId = s.Id LIMIT 1) AS key_name,
      (SELECT g.Type FROM Genres g
        JOIN GenresSongs gs ON gs.GenreId = g.Id
        WHERE gs.SongId = s.Id ORDER BY gs.Id LIMIT 1) AS genre_name,
      (SELECT t.Tempo FROM Tempos t
        WHERE t.SongId = s.Id ORDER BY t.TempoIndex LIMIT 1) AS tempo
    FROM Songs s
    JOIN Files f ON f.SongId = s.Id
    ORDER BY f.Id
  ''');

  return rows.map((r) {
    final composerName = (r['composer_name'] as String?)?.trim();
    final keyName = (r['key_name'] as String?)?.trim();
    final genreName = (r['genre_name'] as String?)?.trim();
    final tempoRaw = r['tempo'];
    int? bpm;
    if (tempoRaw is int) {
      bpm = tempoRaw;
    } else if (tempoRaw is String) {
      bpm = int.tryParse(tempoRaw);
    }
    return _MsbSongRow(
      id: (r['song_id'] as int?) ?? 0,
      fileId: (r['file_id'] as int?) ?? 0,
      title: ((r['title'] as String?)?.trim().isNotEmpty ?? false)
          ? (r['title'] as String)
          : 'Brano ${r['song_id']}',
      composerName: (composerName?.isNotEmpty ?? false) ? composerName : null,
      keySignature: _normalizeKey(keyName),
      period: (genreName?.isNotEmpty ?? false) ? genreName : null,
      bpm: bpm,
      lastPage: (r['last_page'] as int?) ?? 0,
      totalPages: (r['total_pages'] as int?) ?? 0,
      fileSize: (r['file_size'] as int?) ?? 0,
      originalPath: (r['path'] as String?) ?? '',
      createdAt: _epochMsToDateTime(r['creation_date'] as int?),
      updatedAt: _epochMsToDateTime(r['last_modified'] as int?),
    );
  }).toList();
}

Future<List<_MsbSetlistRow>> _querySetlists(Database db) async {
  final setRows =
      await db.rawQuery('SELECT Id, Name FROM Setlists ORDER BY Id');
  final result = <_MsbSetlistRow>[];
  for (final r in setRows) {
    final id = r['Id'] as int;
    final name = ((r['Name'] as String?)?.trim().isNotEmpty ?? false)
        ? r['Name'] as String
        : 'Setlist $id';
    final items = await db.rawQuery(
      'SELECT SongId FROM SetlistSong WHERE SetlistId = ? ORDER BY Id',
      [id],
    );
    result.add(_MsbSetlistRow(
      id,
      name,
      items.map((m) => m['SongId'] as int).toList(),
    ));
  }
  return result;
}

Future<List<_MsbCollectionRow>> _queryCollections(Database db) async {
  final colRows =
      await db.rawQuery('SELECT Id, Name FROM Collections ORDER BY Id');
  final result = <_MsbCollectionRow>[];
  for (final r in colRows) {
    final id = r['Id'] as int;
    final name = ((r['Name'] as String?)?.trim().isNotEmpty ?? false)
        ? r['Name'] as String
        : 'Raccolta $id';
    final items = await db.rawQuery(
      'SELECT SongId FROM CollectionSong WHERE CollectionId = ? ORDER BY Id',
      [id],
    );
    final songIds = items.map((m) => m['SongId'] as int).toSet().toList();
    result.add(_MsbCollectionRow(id, name, songIds));
  }
  return result;
}

// ─────────────────────────────────────────────────────────────────────────────
// Estrazione PDF
// ─────────────────────────────────────────────────────────────────────────────

typedef _ExtractResult = ({List<_MsbSongRow> songs, List<String> warnings});

/// File di ogni brano nel blob, nell'ordine in cui MobileSheets li ha
/// scritti. `null` = lunghezza 0 (file non incluso o duplicato di un altro).
typedef _MsbEntries = Map<int, List<Uint8List?>>;

/// Legge le voci strutturate che seguono il database (vedi [_entryMagic]).
/// Ritorna null se il backup non ha questo formato: in quel caso si usa
/// l'estrazione euristica [_extractPdfsLegacy].
({_MsbEntries entries, List<String> warnings})? _parseEntries(
  Uint8List data,
  int dbEnd,
) {
  final warnings = <String>[];
  final entries = <int, List<Uint8List?>>{};
  var pos = dbEnd;
  if (!_bytesAt(data, pos, _entryMagic)) {
    if (_bytesAt(data, pos, _eofSentinel)) {
      return (entries: entries, warnings: warnings);
    }
    final found = _findSequence(data, _entryMagic, start: pos);
    if (found < 0) return null;
    pos = found;
  }

  while (pos + 8 <= data.length) {
    if (_bytesAt(data, pos, _eofSentinel)) break;
    if (!_bytesAt(data, pos, _entryMagic)) {
      // Voce danneggiata: riparti dalla prossima intestazione valida.
      final next = _findSequence(data, _entryMagic, start: pos + 1);
      warnings
          .add('Dati illeggibili a offset $pos: salto alla voce successiva.');
      if (next < 0) break;
      pos = next;
      continue;
    }
    if (pos + 16 > data.length) break;
    final songId = _readU64(data, pos + 8);
    pos += 16;
    final files = entries.putIfAbsent(songId, () => []);
    while (pos + 8 <= data.length &&
        !_bytesAt(data, pos, _entryMagic) &&
        !_bytesAt(data, pos, _eofSentinel)) {
      final len = _readU64(data, pos);
      pos += 8;
      if (len == 0) {
        files.add(null);
        continue;
      }
      if (len > data.length - pos) {
        warnings.add('Backup troncato: il brano con id $songId è incompleto.');
        pos = data.length;
        break;
      }
      files.add(Uint8List.sublistView(data, pos, pos + len));
      pos += len;
    }
  }
  return (entries: entries, warnings: warnings);
}

/// Ripulisce il contenuto di un file del blob: parte dal vero header PDF e
/// si ferma all'ultimo `%%EOF` (MobileSheets può accodare dati dopo il
/// trailer). Ritorna null se non è un PDF.
Uint8List? _trimPdf(Uint8List chunk) {
  var start = 0;
  if (!(_bytesAt(chunk, 0, _pdfMagic) && _isValidPdfHeader(chunk, 0))) {
    start = _findNextValidPdfHeader(chunk, 0);
    if (start < 0 || start > 1024) return null;
  }
  final eof = _findLastSequence(chunk, _pdfEof, start, chunk.length);
  final end = eof < 0 ? chunk.length : eof + _pdfEof.length;
  return Uint8List.sublistView(chunk, start, end);
}

/// Abbina i file del blob ai brani usando l'Id del brano scritto nel blob,
/// quindi senza dipendere dall'ordine dei file: è ciò che evita di salvare
/// uno spartito col titolo del brano precedente o successivo.
_ExtractResult _extractPdfs(_MsbEntries entries, List<_MsbSongRow> rows) {
  final warnings = <String>[];
  final bySong = <int, List<_MsbSongRow>>{};
  for (final r in rows) {
    bySong.putIfAbsent(r.id, () => []).add(r);
  }

  // Byte assegnati a ogni riga file, e per percorso: due brani che usano lo
  // stesso file hanno i dati solo nella prima voce (la seconda ha lunghezza 0).
  final bytesFor = <_MsbSongRow, Uint8List>{};
  final byPath = <String, Uint8List>{};

  bySong.forEach((songId, files) {
    final chunks = entries[songId] ?? const <Uint8List?>[];
    final used = <int>{};
    // 1. Per posizione: i file sono scritti nell'ordine di Files.Id.
    for (var i = 0; i < files.length && i < chunks.length; i++) {
      final chunk = chunks[i];
      if (chunk == null) continue;
      if (files[i].isPdf && _trimPdf(chunk) == null) continue;
      bytesFor[files[i]] = chunk;
      used.add(i);
    }
    // 2. PDF rimasti senza dati: cerca tra le voci non usate, prima per
    //    dimensione esatta poi la prima che sia un PDF.
    for (final f in files.where((f) => f.isPdf && !bytesFor.containsKey(f))) {
      int? pick;
      for (var i = 0; i < chunks.length; i++) {
        final c = chunks[i];
        if (used.contains(i) || c == null || _trimPdf(c) == null) continue;
        if (c.length == f.fileSize) {
          pick = i;
          break;
        }
        pick ??= i;
      }
      if (pick != null) {
        bytesFor[f] = chunks[pick]!;
        used.add(pick);
      }
    }
    for (final f in files) {
      final b = bytesFor[f];
      if (b != null && f.originalPath.isNotEmpty) {
        byPath.putIfAbsent(f.originalPath, () => b);
      }
    }
  });

  var nextId = rows.fold<int>(0, (m, r) => r.id > m ? r.id : m) + 1;
  final ok = <_MsbSongRow>[];
  bySong.forEach((songId, files) {
    final pdfs = files.where((f) => f.isPdf).toList();
    final title = files.first.title;
    if (pdfs.isEmpty) {
      warnings.add('Saltato "$title": non contiene un PDF '
          '(immagini, ChordPro o testo non sono ancora supportati).');
      return;
    }
    var part = 0;
    for (final f in pdfs) {
      final raw = bytesFor[f] ?? byPath[f.originalPath];
      final pdf = raw == null ? null : _trimPdf(raw);
      if (pdf == null) {
        warnings.add('Saltato "$title" (${p.basename(f.originalPath)}): '
            'PDF non incluso nel backup (file collegato o mancante).');
        continue;
      }
      part++;
      final row =
          part == 1 ? f : f.asPart(id: nextId++, title: '$title ($part)');
      row.pdfBytes = pdf;
      row.pdfSha256 = sha256.convert(pdf).toString();
      ok.add(row);
    }
    if (part > 1) {
      warnings.add('"$title" in MobileSheets ha $part PDF: '
          'importati come brani separati.');
    }
  });

  return (songs: ok, warnings: warnings);
}

/// Estrazione euristica per backup senza voci strutturate: cerca i PDF nel
/// blob in ordine di `Files.Id`. Fragile (un file mancante sposta tutti i
/// successivi), resta solo come ripiego.
_ExtractResult _extractPdfsLegacy(
  Uint8List data,
  int dbEnd,
  List<_MsbSongRow> songs,
) {
  final warnings = <String>[];
  final ok = <_MsbSongRow>[];
  var cursor = dbEnd;

  // ── Algoritmo definitivo dopo iterazioni di debug sul backup reale ────────
  //
  // Insight chiave: nel blob raw del .msb, ogni brano occupa esattamente
  // `fileSize` bytes consecutivi (PDF + eventuali annotation MS appese
  // DOPO il trailer %%EOF). Il cursor avanza quindi di `fileSize`, NON
  // della dimensione del PDF estratto.
  //
  // Per ogni brano:
  //   1. Cerca il prossimo VERO header `%PDF-N.M\n` da `cursor`.
  //   2. Trova %%EOF dentro [pdfStart, pdfStart + fileSize + 4 KiB].
  //      - se trovato → tronca a EOF (rimuove annotation extra)
  //      - se NON trovato → cerca in range esteso fino a 5× fileSize
  //        (caso fileSize obsoleto, PDF cresciuto)
  //   3. Estrai bytes [pdfStart, eofPos + 5].
  //   4. Avanza cursor a `pdfStart + fileSize` per allinearsi al prossimo brano.

  for (final s in songs) {
    final pdfStart = _findNextValidPdfHeader(data, cursor);
    if (pdfStart < 0) {
      warnings.add(
          'Interrotto a "${s.title}": nessun PDF oltre offset $cursor. '
          'I brani successivi potrebbero essere file collegati esternamente, non inclusi nel backup.');
      break;
    }

    // Passata 1: ULTIMO %%EOF entro fileSize + 4 KiB
    int limit1 = pdfStart + s.fileSize + 4 * 1024;
    if (limit1 > data.length) limit1 = data.length;
    int eofPos = _findLastSequence(data, _pdfEof, pdfStart, limit1);

    // Passata 2 (fallback): PRIMO EOF in range esteso 5× fileSize
    if (eofPos < 0) {
      int range2 = s.fileSize * 5;
      if (range2 < 1024 * 1024) range2 = 1024 * 1024;
      int limit2 = pdfStart + range2;
      if (limit2 > data.length) limit2 = data.length;
      final firstEof = _findSequence(data, _pdfEof, start: pdfStart);
      if (firstEof >= 0 && firstEof < limit2) {
        eofPos = firstEof;
      }
    }

    if (eofPos < 0) {
      warnings.add('Saltato "${s.title}" (id=${s.id}): PDF senza trailer %%EOF '
          'da offset $pdfStart. File corrotto o tracce non leggibili.');
      // Avanza comunque di fileSize per stare allineati al prossimo brano.
      cursor = pdfStart + (s.fileSize > 0 ? s.fileSize : _pdfMagic.length);
      continue;
    }

    final pdfEnd = eofPos + _pdfEof.length;
    final pdfBytes = Uint8List.sublistView(data, pdfStart, pdfEnd);

    // Sanity check: dimensione plausibile (200 MiB max).
    if (pdfBytes.length > 200 * 1024 * 1024) {
      warnings.add(
          'Saltato "${s.title}": dimensione anomala (${pdfBytes.length} byte). '
          'Probabilmente delimitatori sbagliati nel parsing.');
      cursor = pdfStart + s.fileSize;
      continue;
    }

    s.pdfBytes = pdfBytes;
    s.pdfSha256 = sha256.convert(pdfBytes).toString();
    ok.add(s);

    // CRITICAL: avanza cursor di fileSize (non di pdfEnd).
    // Le annotation MS vivono in [pdfEnd, pdfStart + fileSize].
    cursor = pdfStart + s.fileSize;
  }

  return (songs: ok, warnings: warnings);
}

// ─────────────────────────────────────────────────────────────────────────────
// Build .ntb
// ─────────────────────────────────────────────────────────────────────────────

final _unsafeChars = RegExp(r'[^A-Za-z0-9._-]+');
String _safePdfFilename(String original, int songId, Set<String> used) {
  var name = original.split('/').last.split('\\').last;
  final dotIdx = name.lastIndexOf('.');
  final stem = dotIdx > 0 ? name.substring(0, dotIdx) : name;
  var cleaned =
      stem.replaceAll(_unsafeChars, '_').replaceAll(RegExp(r'^_+|_+$'), '');
  if (cleaned.isEmpty) cleaned = 'song_$songId';
  var candidate = '$cleaned.pdf';
  var i = 1;
  while (used.contains(candidate)) {
    i++;
    candidate = '${cleaned}_$i.pdf';
  }
  used.add(candidate);
  return candidate;
}

Uint8List _buildNtb({
  required List<_MsbSongRow> songs,
  required List<_MsbSetlistRow> setlists,
  required List<_MsbCollectionRow> collections,
}) {
  final nowIso = DateTime.now().toUtc().toIso8601String();
  final usedFilenames = <String>{};
  final archive = Archive();
  final validSongIds = <int>{};

  // Songs JSON
  final songsJson = <Map<String, dynamic>>[];
  for (final s in songs) {
    if (s.pdfBytes == null) continue;
    final stored = _safePdfFilename(s.originalPath, s.id, usedFilenames);
    s.storedFilename = stored;
    archive
        .addFile(ArchiveFile('pdfs/$stored', s.pdfBytes!.length, s.pdfBytes!));
    songsJson.add({
      'id': s.id,
      'title': s.title,
      'composerName': s.composerName,
      'filePath': stored,
      'totalPages': s.totalPages,
      'lastPage': s.lastPage,
      'status': 'none',
      'keySignature': s.keySignature,
      'bpm': s.bpm,
      'instrument': null,
      'album': null,
      'period': s.period,
      'fileHash': s.pdfSha256,
      'createdAt': (s.createdAt ?? DateTime.now().toUtc()).toIso8601String(),
      'updatedAt': (s.updatedAt ?? DateTime.now().toUtc()).toIso8601String(),
    });
    validSongIds.add(s.id);
  }

  // Setlists JSON — filtra song id non importati
  final setlistsJson = <Map<String, dynamic>>[];
  for (final sl in setlists) {
    final filteredItems = <Map<String, dynamic>>[];
    var pos = 0;
    for (final sid in sl.songIds) {
      if (!validSongIds.contains(sid)) continue;
      filteredItems.add({
        'songId': sid,
        'position': pos++,
        'customStartPage': 0,
      });
    }
    if (filteredItems.isEmpty) continue;
    setlistsJson.add({
      'id': sl.id,
      'title': sl.name,
      'performanceDate': null,
      'createdAt': nowIso,
      'items': filteredItems,
    });
  }

  // Collections JSON — filtra song id non importati
  final collectionsJson = <Map<String, dynamic>>[];
  for (final c in collections) {
    final filtered = c.songIds.where(validSongIds.contains).toList();
    if (filtered.isEmpty) continue;
    collectionsJson.add({
      'id': c.id,
      'name': c.name,
      'color': '#2196F3',
      'createdAt': nowIso,
      'songIds': filtered,
    });
  }

  final backupJson = {
    'version': 3,
    'exportedAt': nowIso,
    'source': 'msb2ntb',
    'songs': songsJson,
    'setlists': setlistsJson,
    'collections': collectionsJson,
    'annotations': <Map<String, dynamic>>[],
    'tags': <Map<String, dynamic>>[],
    'songTags': <Map<String, dynamic>>[],
  };

  final jsonBytes = utf8.encode(json.encode(backupJson));
  archive.addFile(ArchiveFile('backup.json', jsonBytes.length, jsonBytes));

  final zipBytes = ZipEncoder().encode(archive);
  if (zipBytes == null) {
    throw const MsbConversionException('Errore creazione ZIP del .ntb');
  }
  return Uint8List.fromList(zipBytes);
}

// ─────────────────────────────────────────────────────────────────────────────
// Entry point pubblico
// ─────────────────────────────────────────────────────────────────────────────

/// Converte un file `.msb` in un `.ntb` temporaneo. Ritorna il path.
/// Chiama [onProgress] con messaggi di avanzamento.
Future<MsbConversionResult> convertMsb(
  String msbPath, {
  void Function(String message)? onProgress,
}) async {
  onProgress?.call('Lettura file .msb…');
  final data = await File(msbPath).readAsBytes();

  onProgress?.call('Estrazione database SQLite…');
  final (dbBytes, dbEnd) = _extractSqliteBytes(data);

  // Apri DB in tmp e fa le query
  final tmpDir = await getTemporaryDirectory();
  final tmpDbPath = p.join(tmpDir.path, '${const Uuid().v4()}.db');
  await File(tmpDbPath).writeAsBytes(dbBytes);

  late final List<_MsbSongRow> songs;
  late final List<_MsbSetlistRow> setlists;
  late final List<_MsbCollectionRow> collections;

  try {
    final db = await openDatabase(tmpDbPath, readOnly: true);
    try {
      onProgress?.call('Lettura metadati brani…');
      songs = await _querySongs(db);
      if (!songs.any((s) => s.isPdf)) {
        throw const MsbConversionException(
            'Nessun brano PDF trovato nel database MobileSheets.');
      }
      onProgress?.call('Lettura setlist…');
      setlists = await _querySetlists(db);
      onProgress?.call('Lettura raccolte…');
      collections = await _queryCollections(db);
    } finally {
      await db.close();
    }
  } finally {
    try {
      await File(tmpDbPath).delete();
    } catch (_) {}
  }

  onProgress?.call(
      'Estrazione PDF (${songs.map((s) => s.id).toSet().length} brani)…');
  final parsed = _parseEntries(data, dbEnd);
  final _ExtractResult extracted;
  if (parsed != null) {
    final matched = _extractPdfs(parsed.entries, songs);
    extracted = (
      songs: matched.songs,
      warnings: [...parsed.warnings, ...matched.warnings],
    );
  } else {
    final seen = <int>{};
    final legacy = _extractPdfsLegacy(
      data,
      dbEnd,
      songs.where((s) => s.isPdf && s.fileSize > 0).toList(),
    );
    extracted = (
      songs: legacy.songs.where((s) => seen.add(s.id)).toList(),
      warnings: legacy.warnings,
    );
  }
  if (extracted.songs.isEmpty) {
    throw const MsbConversionException(
        'Nessun PDF estratto. I file potrebbero essere "collegati" non inclusi nel backup.');
  }

  onProgress?.call(
      'Costruzione archivio .ntb (${extracted.songs.length} brani, ${setlists.length} setlist, ${collections.length} raccolte)…');
  final ntbBytes = _buildNtb(
    songs: extracted.songs,
    setlists: setlists,
    collections: collections,
  );

  final baseName = p.basenameWithoutExtension(msbPath);
  final ntbPath = p.join(tmpDir.path, '$baseName.ntb');
  await File(ntbPath).writeAsBytes(ntbBytes);

  onProgress?.call('Conversione completata.');
  return MsbConversionResult(
    ntbPath: ntbPath,
    songsImported: extracted.songs.length,
    setlistsImported: setlists.where((s) {
      return s.songIds.any((id) => extracted.songs.any((es) => es.id == id));
    }).length,
    collectionsImported: collections.where((c) {
      return c.songIds.any((id) => extracted.songs.any((es) => es.id == id));
    }).length,
    warnings: extracted.warnings,
  );
}
