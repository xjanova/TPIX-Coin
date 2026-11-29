import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';
import '../models/tx_record.dart';
import '../models/token_info.dart';
import '../models/contact.dart';

/// SQLite database service for TPIX Wallet
/// Stores transactions and custom tokens persistently
class DbService {
  static Database? _db;

  static Future<Database> get database async {
    _db ??= await _initDb();
    return _db!;
  }

  static Future<Database> _initDb() async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, 'tpix_wallet.db');

    return openDatabase(
      path,
      version: 8,
      onCreate: (db, version) async {
        await _createTables(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _createTokensTable(db);
        }
        if (oldVersion < 3) {
          await _createPriceHistoryTable(db);
        }
        if (oldVersion < 4) {
          await _addChainIdColumn(db);
        }
        if (oldVersion < 5) {
          await _createSignHistoryTable(db);
        }
        if (oldVersion < 6) {
          await _createContactsTable(db);
        }
        if (oldVersion < 7) {
          await _addTxTokenColumns(db);
        }
        if (oldVersion < 8) {
          await _txUniquePerSlot(db);
        }
      },
    );
  }

  static Future<void> _createTables(Database db) async {
    // Transactions table
    await db.execute(_txTableSql('transactions'));
    await _createTxIndexes(db);

    // Tokens table
    await _createTokensTable(db);

    // Price history table
    await _createPriceHistoryTable(db);

    // Sign history table (cross-app sign audit log)
    await _createSignHistoryTable(db);

    // Contacts / รายการโปรด (สมุดที่อยู่)
    await _createContactsTable(db);
  }

  /// v7: ธุรกรรมโทเค็น ERC-20 ต้องรู้ว่าเป็นเหรียญอะไร ทศนิยมเท่าไร
  /// ไม่งั้นโอน USDT 1 เหรียญ (1,000,000 หน่วยย่อย) จะโชว์ในประวัติเป็น "0.000000000001 TPIX"
  /// เพิ่มคอลัมน์แบบ nullable → แถวเดิมทั้งหมด = TPIX เหมือนเดิม ไม่ต้องแก้ข้อมูลผู้ใช้
  static Future<void> _addTxTokenColumns(Database db) async {
    final info = await db.rawQuery("PRAGMA table_info('transactions')");
    final have = info.map((c) => c['name']).toSet();
    // เช็กก่อนทุกคอลัมน์ — migration ที่ล้มครึ่งทางแล้วรันซ้ำต้องไม่พัง
    if (!have.contains('token_address')) {
      await db.execute('ALTER TABLE transactions ADD COLUMN token_address TEXT');
    }
    if (!have.contains('token_symbol')) {
      await db.execute('ALTER TABLE transactions ADD COLUMN token_symbol TEXT');
    }
    if (!have.contains('token_decimals')) {
      await db.execute('ALTER TABLE transactions ADD COLUMN token_decimals INTEGER');
    }
  }

  /// hash ไม่ซ้ำ "ภายในกระเป๋าเดียว" — กระเป๋า 1 โอนให้กระเป๋า 2 ในแอพเดียวกัน
  /// ต้องมีแถวทั้งฝั่งส่ง (ช่อง 1) และฝั่งรับ (ช่อง 2)
  static String _txTableSql(String name) => '''
      CREATE TABLE $name(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        tx_hash TEXT NOT NULL,
        from_address TEXT NOT NULL,
        to_address TEXT NOT NULL,
        value TEXT NOT NULL,
        direction TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        block_number INTEGER,
        timestamp INTEGER,
        created_at TEXT NOT NULL,
        wallet_slot INTEGER NOT NULL,
        token_address TEXT,
        token_symbol TEXT,
        token_decimals INTEGER,
        UNIQUE(tx_hash, wallet_slot)
      )
    ''';

  static Future<void> _createTxIndexes(Database db) async {
    await db.execute('CREATE INDEX IF NOT EXISTS idx_tx_slot ON transactions(wallet_slot)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_tx_hash ON transactions(tx_hash)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_tx_timestamp ON transactions(wallet_slot, timestamp DESC)');
  }

  /// v8: เดิม tx_hash UNIQUE ทั้งตาราง → ฝั่งรับของกระเป๋าอีกใบในแอพเดียวกันถูก ignore เงียบ
  /// SQLite แก้ constraint ไม่ได้ → สร้างตารางใหม่ ย้ายข้อมูล แล้วสลับชื่อ (อยู่ใน transaction ของ onUpgrade)
  static Future<void> _txUniquePerSlot(Database db) async {
    await db.execute('DROP TABLE IF EXISTS transactions_v8');
    await db.execute(_txTableSql('transactions_v8'));
    const cols = 'id, tx_hash, from_address, to_address, value, direction, status, '
        'block_number, timestamp, created_at, wallet_slot, token_address, token_symbol, token_decimals';
    await db.execute('INSERT INTO transactions_v8 ($cols) SELECT $cols FROM transactions');
    await db.execute('DROP TABLE transactions');
    await db.execute('ALTER TABLE transactions_v8 RENAME TO transactions');
    await _createTxIndexes(db);
  }

  /// สมุดที่อยู่ — จงใจไม่มี wallet_slot เพราะเป็นข้อมูล "ผู้รับ" ไม่ใช่ "ผู้ส่ง"
  /// บันทึกจากกระเป๋าไหนก็เห็นได้จากทุกกระเป๋า และการล้างกระเป๋าไม่ลบสมุดที่อยู่
  static Future<void> _createContactsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS contacts(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        address TEXT NOT NULL UNIQUE,
        name TEXT NOT NULL,
        note TEXT,
        used_count INTEGER NOT NULL DEFAULT 0,
        last_used_at INTEGER,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_contacts_recent ON contacts(last_used_at DESC)');
  }

  static Future<void> _createSignHistoryTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sign_history(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        timestamp INTEGER NOT NULL,
        source_app TEXT NOT NULL,
        source_scheme TEXT NOT NULL,
        message TEXT NOT NULL,
        message_hash TEXT NOT NULL,
        status TEXT NOT NULL,
        wallet_slot INTEGER NOT NULL,
        nonce TEXT
      )
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_sign_ts ON sign_history(wallet_slot, timestamp DESC)');
  }

  static Future<void> _createTokensTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS tokens(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        contract_address TEXT NOT NULL,
        name TEXT NOT NULL,
        symbol TEXT NOT NULL,
        decimals INTEGER NOT NULL DEFAULT 18,
        wallet_slot INTEGER NOT NULL,
        chain_id INTEGER NOT NULL DEFAULT 4289,
        logo_url TEXT,
        added_at TEXT NOT NULL,
        UNIQUE(contract_address, wallet_slot, chain_id)
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_token_slot ON tokens(wallet_slot)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_token_chain ON tokens(chain_id, wallet_slot)');
  }

  static Future<void> _addChainIdColumn(Database db) async {
    // Recreate tokens table to update UNIQUE constraint for multi-chain support
    // Old: UNIQUE(contract_address, wallet_slot)
    // New: UNIQUE(contract_address, wallet_slot, chain_id)
    // SQLite can't ALTER UNIQUE constraints, so we must recreate the table
    try {
      // Check if chain_id column already exists (fresh v3+ install)
      final tableInfo = await db.rawQuery("PRAGMA table_info('tokens')");
      final hasChainId = tableInfo.any((col) => col['name'] == 'chain_id');

      if (!hasChainId) {
        // Step 1: Rename old table
        await db.execute('ALTER TABLE tokens RENAME TO tokens_old');

        // Step 2: Create new table with updated UNIQUE constraint
        await db.execute('''
          CREATE TABLE tokens(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            contract_address TEXT NOT NULL,
            name TEXT NOT NULL,
            symbol TEXT NOT NULL,
            decimals INTEGER NOT NULL DEFAULT 18,
            wallet_slot INTEGER NOT NULL,
            chain_id INTEGER NOT NULL DEFAULT 4289,
            logo_url TEXT,
            added_at TEXT NOT NULL,
            UNIQUE(contract_address, wallet_slot, chain_id)
          )
        ''');

        // Step 3: Copy data from old table (all existing tokens get chain_id = 4289)
        await db.execute('''
          INSERT INTO tokens(contract_address, name, symbol, decimals, wallet_slot, chain_id, logo_url, added_at)
          SELECT contract_address, name, symbol, decimals, wallet_slot, 4289, logo_url, added_at
          FROM tokens_old
        ''');

        // Step 4: Drop old table
        await db.execute('DROP TABLE tokens_old');
      }
    } catch (e) {
      // Fallback: just try to add the column if recreation failed
      debugPrint('Token table migration failed, trying ALTER fallback: $e');
      try {
        await db.execute('ALTER TABLE tokens ADD COLUMN chain_id INTEGER NOT NULL DEFAULT 4289');
      } catch (e2) {
        debugPrint('ALTER TABLE fallback also failed: $e2');
        // If both fail, the column may already exist from a partial migration.
        // Verify by checking table_info; throw if column truly missing.
        final tableInfo = await db.rawQuery("PRAGMA table_info('tokens')");
        final hasChainId = tableInfo.any((col) => col['name'] == 'chain_id');
        if (!hasChainId) {
          throw Exception('Critical: tokens table missing chain_id column after migration');
        }
      }
    }
    await db.execute('CREATE INDEX IF NOT EXISTS idx_token_slot ON tokens(wallet_slot)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_token_chain ON tokens(chain_id, wallet_slot)');
  }

  static Future<void> _createPriceHistoryTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS price_history(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        price REAL NOT NULL,
        timestamp INTEGER NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_price_ts ON price_history(timestamp)');
  }

  // ================================================================
  // Transaction CRUD
  // ================================================================

  /// Insert a transaction record (ignore if duplicate tx_hash)
  static Future<void> insertTx(TxRecord tx, int walletSlot) async {
    final db = await database;
    await db.insert(
      'transactions',
      {
        'tx_hash': tx.txHash,
        'from_address': tx.fromAddress,
        'to_address': tx.toAddress,
        'value': tx.value,
        'direction': tx.direction,
        'status': tx.status,
        'block_number': tx.blockNumber,
        'timestamp': tx.timestamp,
        'created_at': tx.createdAt,
        'wallet_slot': walletSlot,
        'token_address': tx.tokenAddress?.toLowerCase(),
        'token_symbol': tx.tokenSymbol,
        'token_decimals': tx.tokenDecimals,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// Get transactions for a wallet slot, ordered by newest first
  static Future<List<TxRecord>> getTxForSlot(int walletSlot, {int limit = 200}) async {
    final db = await database;
    final rows = await db.query(
      'transactions',
      where: 'wallet_slot = ?',
      whereArgs: [walletSlot],
      orderBy: 'COALESCE(timestamp, 0) DESC, id DESC',
      limit: limit,
    );
    return rows.map(_rowToTxRecord).toList();
  }

  /// Update transaction status by hash
  static Future<void> updateTxStatus(String txHash, String newStatus) async {
    final db = await database;
    await db.update(
      'transactions',
      {'status': newStatus},
      where: 'tx_hash = ?',
      whereArgs: [txHash],
    );
  }

  /// Check if a transaction hash already exists
  /// [walletSlot] ระบุ = เช็คเฉพาะกระเป๋านั้น (hash เดียวกันมีได้ทั้งฝั่งส่งและฝั่งรับ)
  static Future<bool> txExists(String txHash, {int? walletSlot}) async {
    final db = await database;
    final result = await db.query(
      'transactions',
      columns: ['id'],
      where: walletSlot == null ? 'tx_hash = ?' : 'tx_hash = ? AND wallet_slot = ?',
      whereArgs: walletSlot == null ? [txHash] : [txHash, walletSlot],
      limit: 1,
    );
    return result.isNotEmpty;
  }

  /// Get transaction count for a wallet
  static Future<int> getTxCount(int walletSlot) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT COUNT(*) as cnt FROM transactions WHERE wallet_slot = ?',
      [walletSlot],
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  /// Delete all transactions for a wallet slot
  static Future<void> deleteTxForSlot(int walletSlot) async {
    final db = await database;
    await db.delete('transactions', where: 'wallet_slot = ?', whereArgs: [walletSlot]);
  }

  /// Bulk insert transactions (for migration or scan)
  static Future<void> insertTxBatch(List<TxRecord> txList, int walletSlot) async {
    final db = await database;
    final batch = db.batch();
    for (final tx in txList) {
      batch.insert(
        'transactions',
        {
          'tx_hash': tx.txHash,
          'from_address': tx.fromAddress,
          'to_address': tx.toAddress,
          'value': tx.value,
          'direction': tx.direction,
          'status': tx.status,
          'block_number': tx.blockNumber,
          'timestamp': tx.timestamp,
          'created_at': tx.createdAt,
          'wallet_slot': walletSlot,
          'token_address': tx.tokenAddress?.toLowerCase(),
          'token_symbol': tx.tokenSymbol,
          'token_decimals': tx.tokenDecimals,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
    await batch.commit(noResult: true);
  }

  /// บันทึกผลจาก explorer: แถวใหม่ → เพิ่ม, แถวที่มีอยู่แล้ว → อัปเดตเท่าที่ควร
  ///
  /// - สถานะ 'pending' ที่เราบันทึกตอนส่ง → เปลี่ยนเป็นผลจริงจาก explorer
  /// - แถวที่สแกนบล็อกเจอเป็น "เรียกสัญญาโทเค็น มูลค่า 0" (ยังไม่รู้ว่าเป็นโทเค็นอะไร)
  ///   → เติมข้อมูลโทเค็น/จำนวน/ผู้รับจริงจาก explorer
  /// ไม่แตะแถวที่สมบูรณ์อยู่แล้ว
  static Future<void> upsertTxBatch(List<TxRecord> txList, int walletSlot) async {
    if (txList.isEmpty) return;
    final db = await database;
    await db.transaction((txn) async {
      for (final tx in txList) {
        await txn.insert(
          'transactions',
          {
            'tx_hash': tx.txHash,
            'from_address': tx.fromAddress,
            'to_address': tx.toAddress,
            'value': tx.value,
            'direction': tx.direction,
            'status': tx.status,
            'block_number': tx.blockNumber,
            'timestamp': tx.timestamp,
            'created_at': tx.createdAt,
            'wallet_slot': walletSlot,
            'token_address': tx.tokenAddress?.toLowerCase(),
            'token_symbol': tx.tokenSymbol,
            'token_decimals': tx.tokenDecimals,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        if (tx.status != 'pending') {
          await txn.update(
            'transactions',
            {
              'status': tx.status,
              'block_number': tx.blockNumber,
              'timestamp': tx.timestamp,
            },
            where: "tx_hash = ? AND wallet_slot = ? AND status = 'pending'",
            whereArgs: [tx.txHash, walletSlot],
          );
        }
        if (tx.tokenAddress != null) {
          await txn.update(
            'transactions',
            {
              'from_address': tx.fromAddress,
              'to_address': tx.toAddress,
              'value': tx.value,
              'direction': tx.direction,
              'token_address': tx.tokenAddress!.toLowerCase(),
              'token_symbol': tx.tokenSymbol,
              'token_decimals': tx.tokenDecimals,
            },
            // value = '0' เท่านั้น: ธุรกรรมที่มี TPIX ติดไปด้วย (เช่นสวอป) ห้ามถูกทับด้วยฝั่งโทเค็น
            // จำกัดช่องด้วย — ไม่งั้นการ sync ของกระเป๋าผู้รับไปทับแถวของกระเป๋าผู้ส่ง
            where: "tx_hash = ? AND wallet_slot = ? AND token_address IS NULL "
                "AND token_symbol IS NULL AND value = '0'",
            whereArgs: [tx.txHash, walletSlot],
          );
        }
      }
    });
  }

  // ================================================================
  // Token CRUD
  // ================================================================

  /// Add a custom token for a wallet slot
  static Future<void> addToken(TokenInfo token) async {
    final db = await database;
    await db.insert(
      'tokens',
      {
        'contract_address': token.contractAddress.toLowerCase(),
        'name': token.name,
        'symbol': token.symbol,
        'decimals': token.decimals,
        'wallet_slot': token.walletSlot,
        'chain_id': token.chainId,
        'logo_url': token.logoUrl,
        'added_at': token.addedAt.toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Get all tokens for a wallet slot (optionally filtered by chain)
  static Future<List<TokenInfo>> getTokensForSlot(int walletSlot, {int? chainId}) async {
    final db = await database;
    String where = 'wallet_slot = ?';
    List<Object?> whereArgs = [walletSlot];
    if (chainId != null) {
      where += ' AND chain_id = ?';
      whereArgs.add(chainId);
    }
    final rows = await db.query(
      'tokens',
      where: where,
      whereArgs: whereArgs,
      orderBy: 'added_at ASC',
    );
    return rows.map(_rowToTokenInfo).toList();
  }

  /// Check if a token already exists for this wallet
  static Future<bool> tokenExists(String contractAddress, int walletSlot, {int chainId = 4289}) async {
    final db = await database;
    final result = await db.query(
      'tokens',
      columns: ['id'],
      where: 'contract_address = ? AND wallet_slot = ? AND chain_id = ?',
      whereArgs: [contractAddress.toLowerCase(), walletSlot, chainId],
      limit: 1,
    );
    return result.isNotEmpty;
  }

  /// Remove a token for a wallet slot
  static Future<void> removeToken(String contractAddress, int walletSlot, {int chainId = 4289}) async {
    final db = await database;
    await db.delete(
      'tokens',
      where: 'contract_address = ? AND wallet_slot = ? AND chain_id = ?',
      whereArgs: [contractAddress.toLowerCase(), walletSlot, chainId],
    );
  }

  /// Delete all tokens for a wallet slot
  static Future<void> deleteTokensForSlot(int walletSlot) async {
    final db = await database;
    await db.delete('tokens', where: 'wallet_slot = ?', whereArgs: [walletSlot]);
  }

  // ================================================================
  // Price History CRUD
  // ================================================================

  /// Insert a price point
  static Future<void> insertPricePoint(double price, int timestamp) async {
    final db = await database;
    await db.insert('price_history', {
      'price': price,
      'timestamp': timestamp,
    });
  }

  /// Get price history since a given timestamp
  static Future<List<Map<String, dynamic>>> getPriceHistory(int sinceTimestamp) async {
    final db = await database;
    return db.query(
      'price_history',
      where: 'timestamp >= ?',
      whereArgs: [sinceTimestamp],
      orderBy: 'timestamp ASC',
    );
  }

  /// Get the last recorded price
  static Future<double?> getLastPrice() async {
    final db = await database;
    final rows = await db.query(
      'price_history',
      columns: ['price'],
      orderBy: 'timestamp DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return (rows.first['price'] as num).toDouble();
  }

  /// Get timestamp of last price entry
  static Future<int?> getLastPriceTimestamp() async {
    final db = await database;
    final rows = await db.query(
      'price_history',
      columns: ['timestamp'],
      orderBy: 'timestamp DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['timestamp'] as int;
  }

  /// Get total count of price entries
  static Future<int> getPriceCount() async {
    final db = await database;
    final result = await db.rawQuery('SELECT COUNT(*) as cnt FROM price_history');
    return Sqflite.firstIntValue(result) ?? 0;
  }

  /// Clean up old price data (keep last N days)
  static Future<void> pruneOldPrices({int keepDays = 90}) async {
    final db = await database;
    final cutoff = DateTime.now().subtract(Duration(days: keepDays)).millisecondsSinceEpoch ~/ 1000;
    await db.delete('price_history', where: 'timestamp < ?', whereArgs: [cutoff]);
  }

  // ================================================================
  // Sign History CRUD (cross-app sign audit log)
  // ================================================================

  /// Log a cross-app sign request (approved or rejected)
  /// [status]: 'signed' | 'rejected' | 'wallet_locked' | 'sign_failed'
  static Future<void> logSign({
    required String sourceApp,
    required String sourceScheme,
    required String message,
    required String messageHash,
    required String status,
    required int walletSlot,
    String? nonce,
  }) async {
    final db = await database;
    await db.insert('sign_history', {
      'timestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'source_app': sourceApp,
      'source_scheme': sourceScheme,
      // Truncate message to 500 chars for storage — preview is enough
      'message': message.length > 500 ? '${message.substring(0, 500)}…' : message,
      'message_hash': messageHash,
      'status': status,
      'wallet_slot': walletSlot,
      'nonce': nonce,
    });
  }

  /// Fetch sign history for a wallet, newest first
  static Future<List<Map<String, dynamic>>> getSignHistory(
    int walletSlot, {
    int limit = 100,
  }) async {
    final db = await database;
    return db.query(
      'sign_history',
      where: 'wallet_slot = ?',
      whereArgs: [walletSlot],
      orderBy: 'timestamp DESC',
      limit: limit,
    );
  }

  /// Delete all sign history for a wallet slot
  static Future<void> clearSignHistory(int walletSlot) async {
    final db = await database;
    await db.delete('sign_history',
        where: 'wallet_slot = ?', whereArgs: [walletSlot]);
  }

  /// ล้างข้อมูลที่ผูกกับเลขช่องกระเป๋าทุกช่อง (ใช้ตอน "ลบกระเป๋าทั้งหมด")
  /// รายชื่อผู้ติดต่อกับประวัติราคาไม่ผูกกับกระเป๋า — เก็บไว้
  static Future<void> wipeWalletData() async {
    final db = await database;
    final batch = db.batch()
      ..delete('transactions')
      ..delete('tokens')
      ..delete('sign_history');
    await batch.commit(noResult: true);
  }

  /// Keep only the last N sign records per wallet — called periodically
  /// to prevent history from growing unbounded
  static Future<void> pruneSignHistory(int walletSlot,
      {int keepLast = 200}) async {
    final db = await database;
    await db.execute('''
      DELETE FROM sign_history
      WHERE wallet_slot = ?
        AND id NOT IN (
          SELECT id FROM sign_history
          WHERE wallet_slot = ?
          ORDER BY timestamp DESC
          LIMIT ?
        )
    ''', [walletSlot, walletSlot, keepLast]);
  }

  // ================================================================
  // Contacts CRUD (รายการโปรด / สมุดที่อยู่)
  // ================================================================

  /// บันทึก/แก้ไขรายการโปรด — ที่อยู่ซ้ำถือเป็นการแก้ชื่อของเดิม
  /// คืน id ของแถวที่บันทึก
  static Future<int> saveContact(Contact contact) async {
    final db = await database;
    final address = contact.address.toLowerCase();

    final existing = await db.query('contacts',
        where: 'address = ?', whereArgs: [address], limit: 1);

    if (existing.isNotEmpty) {
      final id = existing.first['id'] as int;
      // แก้เฉพาะชื่อ/โน้ต — สถิติการใช้งานกับวันที่สร้างของเดิมต้องไม่หาย
      await db.update(
        'contacts',
        {'name': contact.name, 'note': contact.note},
        where: 'id = ?',
        whereArgs: [id],
      );
      return id;
    }

    return db.insert('contacts', contact.toRow()..['address'] = address);
  }

  /// รายการโปรดทั้งหมด — ใช้ล่าสุด/บ่อยสุดขึ้นก่อน แล้วค่อยเรียงตามชื่อ
  static Future<List<Contact>> getContacts({int? limit}) async {
    final db = await database;
    final rows = await db.query(
      'contacts',
      orderBy: 'COALESCE(last_used_at, 0) DESC, used_count DESC, name COLLATE NOCASE ASC',
      limit: limit,
    );
    return rows.map(Contact.fromRow).toList();
  }

  /// หาว่าที่อยู่นี้เคยบันทึกชื่อไว้ไหม (ใช้โชว์ชื่อแทนเลข 0x…)
  static Future<Contact?> findContact(String address) async {
    final trimmed = address.trim();
    if (trimmed.isEmpty) return null;
    final db = await database;
    final rows = await db.query('contacts',
        where: 'address = ?', whereArgs: [trimmed.toLowerCase()], limit: 1);
    if (rows.isEmpty) return null;
    return Contact.fromRow(rows.first);
  }

  /// ลบรายการโปรด
  static Future<void> deleteContact(int id) async {
    final db = await database;
    await db.delete('contacts', where: 'id = ?', whereArgs: [id]);
  }

  /// นับการใช้งาน 1 ครั้ง (เรียกหลังส่งสำเร็จ) — ไม่สร้างแถวใหม่ถ้ายังไม่เคยบันทึก
  static Future<void> markContactUsed(String address) async {
    final db = await database;
    await db.rawUpdate(
      'UPDATE contacts SET used_count = used_count + 1, last_used_at = ? WHERE address = ?',
      [
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
        address.trim().toLowerCase(),
      ],
    );
  }

  // ================================================================
  // Helpers
  // ================================================================

  static TxRecord _rowToTxRecord(Map<String, dynamic> row) {
    return TxRecord(
      txHash: row['tx_hash'] as String,
      fromAddress: row['from_address'] as String,
      toAddress: row['to_address'] as String,
      value: row['value'] as String,
      direction: row['direction'] as String,
      status: row['status'] as String,
      blockNumber: row['block_number'] as int?,
      timestamp: row['timestamp'] as int?,
      createdAt: row['created_at'] as String?,
      tokenAddress: row['token_address'] as String?,
      tokenSymbol: row['token_symbol'] as String?,
      tokenDecimals: row['token_decimals'] as int?,
    );
  }

  static TokenInfo _rowToTokenInfo(Map<String, dynamic> row) {
    return TokenInfo(
      contractAddress: row['contract_address'] as String,
      name: row['name'] as String,
      symbol: row['symbol'] as String,
      decimals: row['decimals'] as int? ?? 18,
      walletSlot: row['wallet_slot'] as int,
      chainId: row['chain_id'] as int? ?? 4289,
      logoUrl: row['logo_url'] as String?,
      addedAt: DateTime.tryParse(row['added_at'] as String? ?? ''),
    );
  }

  /// Close database
  static Future<void> close() async {
    await _db?.close();
    _db = null;
  }
}
