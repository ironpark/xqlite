# 서버

와이어 프로토콜 서버(PostgreSQL v3, MySQL, TDS)를 위한 모듈 `xqlite_server`(`src/server/`)입니다. 프로토콜과 상관없는 기반, PostgreSQL 프로토콜(`src/server/pg/`), MySQL/MariaDB 프로토콜(`src/server/mysql/`)이 있고 `xqlite serve --pg PORT --mysql PORT`로 띄웁니다. TDS는 아직 없습니다.

- [구조](#구조)
- [세션과 이벤트](#세션과-이벤트)
- [준비된 문장](#준비된-문장)
- [열의 타입](#열의-타입)
- [오류 분류](#오류-분류)
- [명령 분류](#명령-분류)
- [취소와 세션 목록](#취소와-세션-목록)
- [동시성](#동시성)
- [PostgreSQL 프로토콜](#postgresql-프로토콜)
- [xqlite serve](#xqlite-serve)
- [테스트](#테스트)
- [MySQL 프로토콜](#mysql-프로토콜)
- [다음 단계](#다음-단계)

## 구조

```
클라이언트 ──TCP── Server(Protocol) ── 연결마다 태스크 하나
                        │
                Protocol.serve(conn)          ← 프로토콜이 쓰는 부분 (pg/)
                        │  핸드셰이크, 인증, 메시지 읽기·쓰기
                        ▼
                    Session ── xqlite.Db (클라이언트의 방언, 서버의 DB 파일)
                        │  run(sql, sink): columns / row / complete / failed / notice
                        │  prepare(sql) → Prepared: bind / execute(max_rows, sink)
                        ▼
              types · errors · command  ← 열 타입, SQLSTATE, 명령 태그
```

- 모듈은 Zig API(`xqlite` 모듈)만 씁니다. 엔진 라이브러리와 C ABI에는 네트워크 코드가 들어가지 않습니다.
- 서버에 필요해서 Zig API에 더한 것: `Db.script()`(문장마다 결과를 읽는 스크립트, 텍스트는 한 번만 복사), `Db.interrupt()`(다른 스레드에서 부르는 취소), `Stmt.columnOrigin()`(결과 열이 읽는 테이블 열), `Stmt.columnTypeAlloc()`(그 열의 선언 타입과 그 타입을 쓴 방언), `Stmt.countsChanges()`(바꾼 행 수를 세는 문장인지), `Db.schemaVersion()`(파일을 읽지 않는 스키마 버전), `OpenOptions.column_metadata`(컴파일하며 열의 출처를 기록), `Db.columnConstraints()`(테이블 열의 NOT NULL, PRIMARY KEY, AUTOINCREMENT, UNIQUE, 인덱스: MySQL 열 정의의 플래그).
- 빌드: `build.zig`의 `xqlite_server` 모듈. CLI(`src/cli/serve.zig`)가 가져다 씁니다. `zig build test`가 테스트를 돌립니다. wasm 타깃에서는 빌드하지 않습니다(wasm용 CLI는 이 모듈 없이 빌드하고 `serve`는 오류).
- `-Ddialects`에서 `postgres`나 `mariadb`를 빼도 모듈과 CLI는 빌드됩니다. 프로토콜의 세션은 그 프로토콜의 방언이어야 하므로, 방언이 빠진 프로토콜은 띄우지 않습니다: `xqlite serve --pg`(postgres가 없을 때)와 `--mysql`(mariadb가 없을 때)은 그 사실을 알리고 1로 끝납니다. 그 방언이 필요한 테스트는 건너뜁니다. 라이브러리의 `mysql.Protocol`은 `dialect` 필드로 방언을 고를 수 있어 기본값만 SQLite로 물러납니다([MySQL 프로토콜](#mysql-프로토콜)).

| 파일 | 내용 |
| --- | --- |
| `Server.zig` | `Server(Protocol)`: 리슨, 연결마다 태스크, 연결 수 제한, 종료. `Connection`(소켓의 reader·writer, `openSession()`), `Config` |
| `Session.zig` | 한 클라이언트의 연결. 스크립트를 문장 단위로 돌려 이벤트로 알림. 준비된 문장(`prepare()`, `Prepared`). 트랜잭션 상태, PostgreSQL의 실패한 트랜잭션과 암묵적 트랜잭션 |
| `Registry.zig` | 세션 id와 비밀 키, 바깥에서 오는 취소 요청, 연결 수 |
| `errors.zig` | 오류의 SQLSTATE: 엔진·방언이 남긴 것, 없으면 확장 결과 코드의 것 |
| `command.zig` | 컴파일 전에 문장 텍스트로 정하는 명령(실패한 트랜잭션에서) |
| `test.zig` | 루프백 TCP 위의 테스트용 줄 프로토콜 |
| `pg/root.zig` | PostgreSQL 프로토콜의 `Protocol`, `Config`(인증, 데이터베이스 이름, `server_version`) |
| `pg/Backend.zig` | 한 PostgreSQL 클라이언트: startup, 인증, 단순 질의, 확장 질의(문장과 포털), `COPY`의 데이터 주고받기 |
| `pg/Hub.zig` | PostgreSQL 세션이 함께 쓰는 상태: advisory lock과 `NOTIFY`의 알림([알림과 advisory lock](#알림과-advisory-lock)) |
| `pg/copy.zig` | `COPY`의 텍스트·CSV 줄 읽기와 쓰기, 이진 형식의 틀 |
| `pg/wire.zig` | 메시지 틀: 타입 바이트, 길이, 본문. 읽기와 쓰기 |
| `pg/usertypes.zig` | 데이터베이스가 정의한 타입(열거형과 그 배열)의 OID와 이진 형식. 방언의 훅 `user_types`가 목록을 줍니다 |
| `pg/values.zig` | `types.Logical` → 타입 OID·typlen·typmod, 값의 텍스트·이진 형식, 매개변수 읽기 |
| `pg/auth.zig` | cleartext, MD5, SCRAM-SHA-256 |
| `pg/test.zig` | 테스트용 최소 PostgreSQL 클라이언트와 루프백 테스트 |
| `mysql/` | MySQL/MariaDB 프로토콜([MySQL 프로토콜](#mysql-프로토콜)) |

## 세션과 이벤트

`Session.run(sql, sink)`은 스크립트를 한 문장씩 컴파일해 돌리고, 결과를 프로토콜과 상관없는 이벤트로 `sink`에 넘깁니다. 프로토콜은 이 이벤트를 자기 메시지로 씁니다.

| 이벤트 | 언제 | PostgreSQL | MySQL | TDS |
| --- | --- | --- | --- | --- |
| `columns([]Column)` | 결과 열이 있는 문장의 행 앞(행이 없어도) | RowDescription | 열 정의 | COLMETADATA |
| `row(*Row)` | 행마다 | DataRow | 행 | ROW |
| `complete(Complete)` | 문장이 끝나면. 명령, 반환한 행 수, 바꾼 행 수, 마지막 rowid | CommandComplete | OK / EOF | DONE |
| `failed(Failure)` | 실패한 문장. 스크립트는 거기서 멈춤 | ErrorResponse | ERR | ERROR + DONE |

- 표현식 열의 타입은 문장이 매긴 타입(`engine.resultType()`)이고, 없으면 첫 행 값의 저장 클래스로 정합니다. 그래서 `columns`는 첫 `step()` 뒤에 나갑니다. 행도 없으면 `unknown`입니다. 준비된 문장의 `columns`는 실행 전의 것입니다([준비된 문장](#준비된-문장)).
- 세션은 `column_metadata`로 열므로 열의 출처를 찾으려고 문장을 다시 컴파일하지 않습니다. 테이블 열의 선언 타입은 연결이 메모리에 둔 카탈로그(`catalog/meta.zig`)에서 읽고, 그 데이터베이스의 스키마가 바뀌면(이 연결이든 다른 연결이든) 다시 읽습니다. 그래서 같은 테이블을 읽는 질의는 `xq_catalog`를 다시 보지 않습니다([메모리의 카탈로그](architecture.md#메모리의-카탈로그)).
- 바꾼 행 수(`Complete.changes`)는 엔진이 정합니다(`Stmt.countsChanges()`). 방언이 DML로 바꾸는 문장(`MERGE`, `TRUNCATE`)도 셉니다.
- `Row.value(i)`는 빌린 값입니다. sink가 돌아가기 전까지만 유효합니다.
- 실패한 문장은 `run()`의 오류가 아니라 `failed` 이벤트입니다. `run()`의 오류는 sink의 오류(클라이언트가 떠남)와 메모리 부족뿐입니다.
- `Options.abort_failed_transactions`: PostgreSQL의 규칙입니다. 트랜잭션 안에서 문장이 실패하면 트랜잭션이 끝날 때까지 `ROLLBACK` 말고는 모두 `25P02`로 실패하고, `COMMIT`은 롤백합니다(`ROLLBACK` 태그). PostgreSQL처럼 이 판정(`Session.admit()`)은 문장을 컴파일하기 전에 하고, 확장 질의의 Execute도 같은 함수를 씁니다. 쓰는 문장이 취소되거나 디스크가 차서 엔진이 트랜잭션 전체를 되돌렸을 때도 클라이언트에게는 실패한 트랜잭션으로 남습니다(뒤의 문장이 자동 커밋되지 않음). 끄면 SQLite·MySQL·SQL Server처럼 실패한 문장만 되돌립니다.
- `Options.implicit_transactions`: PostgreSQL의 암묵적 트랜잭션 블록입니다. 트랜잭션 밖에서 스크립트의 문장들(문장이 둘 이상일 때)이나 `sync()`까지 실행한 준비된 문장들은 세션이 연 트랜잭션 하나에서 돌고, 스크립트 끝이나 `sync()`에서 커밋됩니다. 문장이 실패하면 그 앞의 문장까지 롤백됩니다. 그 안의 `BEGIN`은 트랜잭션을 클라이언트의 것으로 바꾸고, `COMMIT`/`ROLLBACK`은 경고(`notice`, `25P01` "there is no transaction in progress")와 함께 그것을 끝냅니다(트랜잭션 밖에서는 경고만). `SAVEPOINT`, `RELEASE`, `ROLLBACK TO`는 클라이언트의 `BEGIN` 안에서만 되고 그 밖에서는 `25P01`입니다. `VACUUM`, `ATTACH`, `DETACH`, `PRAGMA`, `USE`는 암묵적 트랜잭션을 열지 않고, `SET`, `RESET`, `SHOW`는 여러 문장의 스크립트에서만 엽니다(실패하면 그 `SET`도 되돌아갑니다).
- `notice(Notice)`는 선택 이벤트입니다. sink에 `pub fn notice`가 없으면 부르지 않습니다. 세션의 경고와 문장의 알림(`Stmt.notices()`: PostgreSQL 방언의 `table "t" does not exist, skipping` ...)이 나가고, 문장의 알림은 문장이 실행될 때마다 첫 `step()` 뒤, 컴파일할 때의 것은 `columns` 앞에, 실행하며 낸 것은 `columns` 뒤, 그것을 낸 행이나 `complete` 앞에 나갑니다. 문장이 실행 중에 실패하면 긴 이름을 자른 알림(`42622`)은 오류 앞에 나가고, 컴파일에 실패하면 알림이 없습니다. 연결의 설정이 빼는 수준(`Db.noticeLevel()`: PostgreSQL의 `client_min_messages`)의 것은 보내지 않습니다. `Notice`에는 수준(`NOTICE`, `WARNING`), SQLSTATE, `fields`(`ErrorFields`: 메시지, 있으면 `DETAIL`, `HINT`, `CONTEXT`)가 있습니다.
- `SET`은 결과가 없습니다. 방언이 `SET`을 질의로 돌려도(PostgreSQL의 `set_config()`) `columns`·`row` 없이 `complete`만 나갑니다.
- `status()`: `idle`, `in_transaction`, `aborted`. PostgreSQL ReadyForQuery의 `I`/`T`/`E`, MySQL의 `SERVER_STATUS_IN_TRANS`입니다. 세션이 연 암묵적 트랜잭션은 `idle`입니다.
- `markFailed()`: 프로토콜이 스스로 낸 문장의 실패(보낼 수 없는 값, 읽을 수 없는 매개변수) 뒤에, 문장의 실패처럼 암묵적 트랜잭션을 롤백하거나 열린 트랜잭션을 실패로 표시합니다.

## 준비된 문장

확장 질의(PostgreSQL의 Parse/Bind/Execute, MySQL의 `COM_STMT_PREPARE`/`COM_STMT_EXECUTE`)를 위한 프로토콜 중립 API입니다.

```zig
const p = try session.prepare(sql, &sink) orelse return; // 실패는 sink.failed()로 알림
defer p.close();
p.parameterCount(); p.parameterType(1); p.columns;      // 실행 전의 설명
try p.bind(1, .{ .integer = 42 });                       // 값은 복사됨, 바인딩은 남음
switch (try p.execute(max_rows, &sink)) { .complete, .suspended, .failed, .empty => {} }
try session.sync(&sink);                                 // 암묵적 트랜잭션의 끝
```

- `prepare()`는 문장 하나만 받습니다. 둘 이상이면 `42601` "cannot insert multiple commands into a prepared statement", 빈 텍스트는 문장 없는 `Prepared`(`execute()`가 `.empty`)입니다. 컴파일 실패는 문장의 실패처럼 트랜잭션을 실패시킵니다. 실패한 트랜잭션에서는 `ROLLBACK`/`COMMIT` 말고는 준비하지 않습니다(`25P02`, PostgreSQL의 Parse와 같음).
- `columns`는 실행 전의 결과 열입니다. 테이블 열은 그 선언 타입, 식은 문장이 매긴 타입(`engine.resultType()`), 모르면 `unknown`입니다. 스키마가 바뀌어 문장이 다시 컴파일되면(`Stmt.recompileCount()`) 다음 실행이 시작할 때 다시 설명합니다(`SELECT *`에 더한 열).
- 실행이 sink에 보내는 `columns`는 이 `columns`에서 `unknown`인 식만 첫 행 값의 저장 클래스로 정한 것입니다(`run()`과 같음, 행이 없으면 그대로). 이미 설명을 보낸 프로토콜은 무시합니다(PostgreSQL: `Describe`의 타입으로 행을 씀). 실행 응답에 열 정의를 다시 보내는 MySQL은 이것을 씁니다.
- `parameterType(i)`는 `Stmt.parameterType()`입니다. `INTEGER PRIMARY KEY`(rowid의 별칭)인 열과 비교한 매개변수는 아직 타입이 없습니다(엔진).
- `execute(max_rows, sink)`: 실행을 시작하거나 이어 갑니다. 시작할 때 첫 행을 읽고 `columns`(위의 것), 행을 최대 `max_rows`개(0이면 모두), 끝나면 `complete`(그 호출의 행 수)나 `failed`. `max_rows`개를 보내면 `.suspended`이고, 다음 호출이 이어 갑니다(미리 읽지 않으므로 남은 행이 없어도 `.suspended`일 수 있음: PostgreSQL과 같음). `admit()`과 암묵적 트랜잭션 규칙은 `run()`의 문장과 같습니다.
- `bind()`와 `clearBindings()`는 진행 중인 실행을 끝냅니다(`reset()`). sink의 오류(클라이언트가 떠남)도 실행을 끝냅니다.
- 한 `Prepared`는 실행을 하나만 가집니다. 같은 문장의 포털이 여럿이면 프로토콜이 문장을 다시 준비합니다(`pg/Backend.zig`).
- 두 프로토콜이 이 API를 씁니다: PostgreSQL의 문장과 포털(`pg/Backend.zig`), MySQL의 `COM_STMT_*`(`mysql/prepared.zig`: 문장 id, 클라이언트가 묶은 매개변수 타입, `SEND_LONG_DATA`, 이진 매개변수만 MySQL의 것). MySQL 세션은 `implicit_transactions`와 `abort_failed_transactions`를 끄므로 준비·실행에 트랜잭션 규칙이 끼지 않습니다.

## 열의 타입

클라이언트는 행 앞에 받은 열 타입으로 값을 읽습니다. 예를 들어 PostgreSQL 방언의 `boolean` 열은 SQLite에 0/1로 저장되지만 PostgreSQL 클라이언트에는 `t`/`f`로 가야 합니다. 그래서 열의 타입은 SQLite의 선언 타입이 아니라 테이블을 만든 방언의 선언 타입(`xq_catalog`의 `type` 키)에서 옵니다.

- `Stmt.columnTypeAlloc(gpa, i)`: 결과 열이 테이블 열이면 그 열의 방언 타입(`character varying(20)`, `DATETIME2(3)`, `NUMBER(10,2)`)과 그 테이블을 만든 방언, 카탈로그 항목이 없으면 SQLite 선언 타입과 `.sqlite`. 세션의 방언이 아니라 테이블을 만든 방언으로 읽습니다(PostgreSQL 세션이 MariaDB가 만든 테이블을 읽을 때). 표현식이면 문장이 매긴 타입의 철자와 문장의 방언(PostgreSQL의 `a + 1`은 `integer`, `count(*)`는 `bigint`), 모르면 null.
- `Stmt.parameterType(i)`: 문장이 매개변수에 매긴 타입(비교·연산의 상대, 저장되는 열의 타입). `Prepared.parameterType()`으로 확장 질의(`ParameterDescription`)가 씁니다.
- 세션은 열의 타입을 `xqlite.display.Columns`로 읽습니다(상태가 없고, 테이블 열은 연결이 메모리에 둔 카탈로그에서). 같은 것을 셸도 씁니다([값 표시](architecture.md#값-표시)).
- `xqlite.types.parse(dialect, name)`: 이름을 `Type`(`logical`, `length`, `precision`, `scale`)으로 읽습니다. 방언마다 다른 것: SQLite의 정수·실수는 모두 64비트, MariaDB·MSSQL의 `TINYINT`는 `int1`, MSSQL의 `BIT`은 `boolean`, Oracle의 `DATE`는 시각이 있어 `timestamp`, Oracle의 `NUMBER(p)`는 자릿수에 따라 정수.
- 각 프로토콜이 `Logical`을 자기 코드로 바꿉니다(PostgreSQL의 타입 OID, MySQL의 `MYSQL_TYPE_*`, TDS의 타입 토큰). 값의 텍스트는 `xqlite.display.text()`가 그 방언의 클라이언트가 보는 대로 만듭니다(PostgreSQL의 `t`/`f`, `numeric(10,2)`의 `1.50`).

## 오류 분류

클라이언트와 ORM은 메시지가 아니라 코드로 오류를 구분합니다. 유일성 위반은 PostgreSQL에서 `23505`, MySQL에서 1062, SQL Server에서 2627입니다. 엔진과 방언이 오류를 낼 때 그 오류가 무엇인지 함께 남기므로(`ErrorInfo.sqlstate`, `ErrorInfo.dialect_number`, [방언 아키텍처의 오류 코드](architecture.md#오류-코드)), 서버는 메시지를 읽지 않습니다.

- `Failure.sqlstate`는 `errors.sqlstate(code, recorded)`입니다. 남긴 SQLSTATE가 있으면 그것이고, 없으면 확장 결과 코드가 구분하는 것입니다: `CONSTRAINT_UNIQUE`/`PRIMARYKEY` → `23505`, `NOTNULL` → `23502`, `FOREIGNKEY` → `23503`, `CHECK` → `23514`, `BUSY` → `55P03`, `BUSY_SNAPSHOT` → `40001`, `INTERRUPT` → `57014`, `READONLY` → `25006` ... 둘 다 없으면 일반 오류 `HY000`입니다.
- `Failure.number`는 방언의 번호입니다(MariaDB 세션의 1146, MSSQL 세션의 208, Oracle 세션의 942). MySQL 프로토콜과 TDS는 이 번호를 그대로 보내고, 없으면 SQLSTATE에서 정합니다.
- 세션이 스스로 내는 것: 실패한 트랜잭션의 `25P02`, 연결 수 초과의 `53300`(`errors.in_failed_transaction`, `errors.too_many_connections`).

## 명령 분류

문장이 무엇인지는 그것을 파싱한 방언이 기록합니다(`Stmt.command()`: 동사, DDL의 객체 종류, `CREATE TABLE ... AS`·`ROLLBACK TO`·`AND CHAIN`인지, `src/sql/command.zig`). PostgreSQL의 명령 태그(`INSERT 0 3`, `CREATE INDEX`), MySQL OK 패킷의 바뀐 행 수, 결과를 보낼지, 트랜잭션 규칙이 이것을 봅니다.

- 컴파일하는 동안 `ir.stmt.command()`로 `Parse.xq_command`에 적고 `Vdbe.xq_command`로 옮깁니다. 처음 적은 것이 남습니다: 프론트엔드가 다르게 낮추는 문장(`SET`, `SHOW`, `MERGE`, `TRUNCATE`, `DECLARE` ...)은 자기 것을 먼저 적고, 나머지는 `lower.commandOf()`가 트리로, SQLite 방언은 파서가 문법으로 적습니다. PostgreSQL의 `EXECUTE`는 적지 않으므로 실행하는 문장의 명령이 남습니다.
- 텍스트로 정하는 `command.classify(sql)`은 컴파일하기 전에 알아야 하는 곳, 실패한 트랜잭션에만 씁니다(`ROLLBACK`과 `COMMIT`만 통과). 아래는 그 규칙입니다.
- 주석과 `WITH` 절을 건너뜁니다. `WITH x AS (...) DELETE ...`는 `DELETE`입니다. 모든 방언의 따옴표(`'...'`, `"..."`, `` `...` ``, `[...]`, 겹친 따옴표는 따옴표 하나)를 알아서, 문자열과 이름 안의 키워드는 보지 않습니다. 어느 한 방언의 규칙이 아니므로 MySQL의 백슬래시 이스케이프는 모릅니다. 주석, 따옴표, 단어는 렉서들의 스캐너(`pkg/sql/lexer`)로 읽습니다.
- `CREATE`/`DROP`/`ALTER`는 수식어를 뺀 객체 종류를 씁니다: `CREATE UNIQUE INDEX` → `INDEX`, `CREATE OR REPLACE VIEW` → `VIEW`, `CREATE MATERIALIZED VIEW` → `MATERIALIZED VIEW`.
- 별칭: `START TRANSACTION` → `BEGIN`, `END` → `COMMIT`, `REPLACE INTO` → `INSERT`, `EXEC`/`CALL` → `EXECUTE`.

## 취소와 세션 목록

취소 요청은 세션 바깥에서 옵니다. PostgreSQL의 CancelRequest는 새 연결로 와서 프로세스 id와 비밀 키로 세션을 가리키고, MySQL의 `KILL QUERY`는 다른 세션의 문장입니다.

- `Connection.openSession()`이 세션을 `Registry`에 등록하고 `Ticket`(id, 비밀 키)을 받습니다. 프로토콜은 이것을 클라이언트에 알립니다(BackendKeyData, 연결 id, SPID).
- `Registry.cancel(id, key)`가 그 세션의 `Db.interrupt()`를 부릅니다. 원자 변수라서 어느 스레드에서 불러도 됩니다. 세션이 닫히는 중이 아니도록 레지스트리의 뮤텍스를 잡은 채로 부릅니다.
- 세션이 엔진이 아닌 것을 기다리는 프로토콜은 `Registry.onCancel(id, callback)`으로 취소를 함께 듣습니다(PostgreSQL의 advisory lock).
- SQLite처럼 문장이 시작할 때 실행 중인 문장이 없으면 걸려 있던 인터럽트를 지웁니다. 그래서 문장 사이에 온 취소는 다음 문장을 멈추지 않습니다. PostgreSQL과 같은 동작입니다.
- `Config.max_connections`를 넘는 세션은 `error.TooManySessions`입니다(SQLSTATE `53300`은 프로토콜이 보냄).
- 아직 로그인하지 않은 연결은 세션을 차지하지 않고 따로 셉니다(`Server.zig`의 `Logins`). `max_connections`개(적어도 16개)까지이고, 넘으면 받자마자 닫습니다. `Config.login_timeout_ms`(기본 10초) 안에 로그인하지 않으면 소켓을 닫습니다(0.25배까지 늦을 수 있음). 로그인은 프로토콜이 `Connection.openSession()`을 부를 때 끝난 것이므로, 프로토콜은 인증한 뒤에 부릅니다.

## 동시성

- 연결마다 `std.Io`의 태스크 하나(`Group.concurrent`)입니다. `std.Io.Threaded`에서는 스레드 하나입니다. 세션의 문장은 그 태스크에서 돌므로, 느린 질의는 자기 클라이언트만 잡습니다.
- 세션마다 같은 DB 파일을 따로 엽니다. 엔진의 멀티스레드 모드에서 서로 다른 연결은 서로 다른 스레드에서 동시에 써도 됩니다([C API의 스레드](c-api.md#스레드)). POSIX 잠금 표는 프로세스 전역입니다.
- 기본 `Config.open`은 WAL과 busy timeout 5초입니다. 한 세션이 쓰는 동안 다른 세션이 읽고, 쓰기끼리는 기다립니다. 쓰는 쪽은 파일에 하나뿐이라(행 단위 잠금이 없음) 다른 행을 고쳐도 기다리고, 두 경우에는 실패합니다.
  - 앞의 쓰기 트랜잭션이 5초 안에 끝나지 않으면 `55P03` "canceling statement due to lock timeout"(MySQL 1205). PostgreSQL 방언의 `lock_timeout`이 0이 아니면 5초 대신 그 시간입니다(더 길어도).
  - 스냅숏을 지키는 트랜잭션(아래)이 읽은 뒤 다른 세션이 커밋했고 그다음에 쓰려 하면 `40001` "could not serialize access due to concurrent update"(MySQL 1213). 클라이언트가 트랜잭션을 다시 해야 합니다.
- **클라이언트의 트랜잭션 안에서도 쓰기는 기다립니다**(`BEGIN; UPDATE ...; COMMIT`). SQLite는 트랜잭션이 이미 읽었으면 쓰기 잠금을 기다리지 않는데, 방언의 문장은 컴파일할 때부터 카탈로그를 읽습니다. 그래서 세션이 문장마다 두 가지를 합니다(`src/sql/txnwait.zig`, C API와 SQLite 방언의 트랜잭션은 그대로임).
  - `Db.refreshSnapshot()`: 문장을 컴파일하기 전과 실행하기 전에, 앞의 문장이 남긴 읽기 트랜잭션을 끝냅니다. 새로 시작한 스냅숏은 그때까지 커밋된 것을 봅니다. 쓰기를 시작한 트랜잭션은 잠금을 그대로 가집니다. 트랜잭션 안에서 쉬는 클라이언트도 옛 스냅숏을 쥐고 있지 않습니다.
  - `Stmt.acquireLocks()`: 쓰는 문장이 실행되기 전에 쓰는 데이터베이스의 쓰기 잠금을 busy timeout(또는 `lock_timeout`)까지 기다려 잡습니다. 문장은 잠금 아래에서 가장 새 스냅숏으로 시작하므로 갱신이 사라지지 않습니다. 기다리는 동안 취소하거나 `statement_timeout`이 지나면 `57014`입니다. PostgreSQL 방언에서는 자동 커밋의 문장이 기다리는 동안의 취소도 그렇습니다.
  - 스냅숏은 PostgreSQL의 격리 수준을 따릅니다. `READ COMMITTED`(기본)는 문장마다 새것이고, `REPEATABLE READ`와 `SERIALIZABLE`은 첫 질의의 것을 끝까지 지킵니다. `LOCK TABLE ... IN SHARE MODE` 뒤에도 지킵니다. MariaDB 방언은 `SERIALIZABLE`이라고 답하므로 첫 질의부터 지킵니다: `BEGIN; SELECT; UPDATE`는 그 사이 다른 세션이 커밋했으면 1213입니다. `SELECT ... FOR UPDATE`로 시작하면 기다립니다.
  - `SELECT ... FOR UPDATE`, `FOR SHARE` 등(MariaDB의 `LOCK IN SHARE MODE`도)은 트랜잭션 안에서 쓰기 잠금을 먼저 잡습니다. 행이 아니라 파일의 잠금이므로 `FOR SHARE`끼리도 기다립니다. `NOWAIT`는 바로 `55P03`(MySQL 1205)이고, `SKIP LOCKED`는 건너뛸 행을 알 수 없어 기다립니다.
  - 멈춰 둔 포털(행 수 제한이 있는 `Execute`)이 열려 있는 동안에는 스냅숏을 바꿀 수 없습니다. 그 트랜잭션이 처음 쓸 때 다른 세션이 이미 커밋했으면 `40001`입니다. `DECLARE`의 커서는 행을 따로 가지므로 상관없습니다.
- 기본 `Config.open`은 `confined`이기도 합니다. 클라이언트의 SQL은 서버의 데이터베이스 파일에만 닿습니다. 파일의 `ATTACH`, `VACUUM INTO`, 다른 세션이나 프로세스에 영향을 주는 PRAGMA 설정(`journal_mode`, `locking_mode`, `writable_schema`, `xq_dialect` ...)은 `42501`(MySQL 1227)입니다([Zig API](zig-api.md)의 `OpenOptions`). 서버 모듈을 직접 쓰는 프로그램은 `Config.open`에서 끌 수 있습니다.
- `run()`은 취소될 때까지 받습니다. 호출하는 쪽이 `io.concurrent(Server.run, .{&server})`로 돌리고 그 future를 cancel하면 연결 태스크도 모두 취소됩니다.

## PostgreSQL 프로토콜

`pg.Protocol`(`src/server/pg/`)은 PostgreSQL의 frontend/backend 프로토콜 3.0입니다. 세션은 PostgreSQL 방언으로, `abort_failed_transactions`와 `implicit_transactions`를 켜고 엽니다.

```zig
var protocol: server.pg.Protocol = .init(io, .{ .auth = .{ .method = .@"scram-sha-256", .password = pw } });
var srv = try server.Server(server.pg.Protocol).init(io, gpa, &protocol, .{ .address = addr, .path = "app.db" });
```

### 시작과 인증

- `SSLRequest`와 `GSSENCRequest`에는 `N`을 답합니다(TLS 없음: `sslmode=prefer`는 평문으로 이어 가고 `require`는 실패). `CancelRequest`는 `Registry.cancel(pid, key)`이고 답하지 않습니다.
- `StartupMessage` 3.0: `user`(없으면 `28000`), `database`(없으면 사용자 이름), `application_name`, `options`(`-c name=value`, `--name=value`, 모르는 이름이면 FATAL). `application_name`과 `options`의 값은 방언의 `xq_pg_startup_setting()`으로 정하므로 그 값이 세션의 값이자 `RESET`이 돌아가는 값입니다(PostgreSQL과 같음). 데이터베이스 이름은 `current_database()`, `pg_database.datname`, `information_schema`의 `table_catalog`가 됩니다(숨은 설정 `xqlite.database`). 그 밖의 설정(`client_encoding`, `DateStyle`, `extra_float_digits` ...)은 무시합니다(보내는 값은 늘 UTF-8이고 ISO 형식이며 `ParameterStatus`가 그렇게 알림). 3.x의 더 높은 마이너 버전이나 `_pq_.` 옵션에는 `NegotiateProtocolVersion`(3.0)을 보냅니다.
- 데이터베이스 이름: 서버는 파일 하나를 내놓으므로 어떤 이름이든 그 파일입니다. `Config.database`(`--database`)를 주면 그 이름만 받습니다(아니면 `3D000`).
- 인증(`auth.Config`): `trust`(기본), `password`(cleartext), `md5`, `scram-sha-256`. 비밀번호는 하나(모든 사용자)이고, `user`를 주면 그 사용자만 받습니다(아니면 `28000` "role does not exist"). 틀리면 `28P01`. SCRAM은 RFC 5802/7677을 따르고 채널 바인딩은 없습니다(`SCRAM-SHA-256-PLUS`를 알리지 않고, `p=`를 요구하는 클라이언트는 거절). 키(StoredKey, ServerKey)는 시작할 때 무작위 소금과 4096회 PBKDF2로 한 번 만듭니다. 비밀번호는 정규화(SASLprep)하지 않으므로 ASCII 비밀번호가 PostgreSQL과 같게 동작합니다. 인증 전의 메시지는 10000바이트까지입니다.
- 그 뒤: `AuthenticationOk`, `ParameterStatus`(`server_version` "18.6 (xqlite)" — 방언의 `SHOW server_version`, `server_version_num` 180006, `version()`의 "PostgreSQL 18.6"과 같은 릴리스. psql 18이 주 버전이 다르다는 경고를 내지 않음, `server_encoding` UTF8, `integer_datetimes` on, `is_superuser` on, `session_authorization`, `default_transaction_read_only`, `in_hot_standby`, `scram_iterations` 4096, 그리고 세션의 값인 `application_name`, `client_encoding`(UTF8), `DateStyle`("ISO, MDY"), `IntervalStyle`, `TimeZone`, `standard_conforming_strings`, PostgreSQL 18처럼 `search_path`(`Db.reported_settings`, 시작 옵션이 바꾼 것도). 이 설정들은 `SET`·`RESET`·`set_config()`로 값이 바뀌면 다음 `ReadyForQuery` 앞에 다시 알림(PostgreSQL의 GUC_REPORT. 마지막으로 보낸 값과 같아지면 보내지 않음)), `BackendKeyData`(세션의 `Ticket`), `ReadyForQuery`(`Session.status()`의 `I`/`T`/`E`).

### 단순 질의

- `Query`의 텍스트는 스크립트입니다(`Session.run()`): 문장마다 `RowDescription`, `DataRow`, `CommandComplete`. 문장이 실패하면 `ErrorResponse`를 보내고 나머지는 돌리지 않으며, 암묵적 트랜잭션이면 앞의 문장도 롤백됩니다. 문장이 없으면 `EmptyQueryResponse`. 끝에 `ReadyForQuery`.
- 명령 태그: `SELECT n`(VALUES도, `CREATE TABLE ... AS`·`SELECT ... INTO`는 넣은 행 수: PostgreSQL 방언의 CREATE TABLE AS는 `Hooks.count_create_as`로 행을 `changes()`에 셈), `INSERT 0 n`, `UPDATE n`, `DELETE n`, `MERGE n`, `TRUNCATE TABLE`, `CALL`, 커서의 `DECLARE CURSOR`, `FETCH n`(보낸 행 수), `MOVE n`(지나간 행 수: 방언이 문장의 `changes()`로 셈), `CLOSE CURSOR`, `CLOSE CURSOR ALL`, `LOCK TABLE`, `COPY n`, `EXECUTE`는 그것이 실행한 문장의 태그, `START TRANSACTION`(`BEGIN`은 `BEGIN`), 나머지는 명령 분류의 단어(`CREATE TABLE`, `BEGIN`, `SET`, `RESET`, `COMMENT` ...). `SET`, `RESET`, `DECLARE`, `MOVE`, `CLOSE`, `PREPARE`, `DEALLOCATE`, `DISCARD`, `LOCK`, `LISTEN`, `UNLISTEN`, `NOTIFY`와 DDL은 행을 보내지 않습니다.
- 이진 커서(`DECLARE ... BINARY CURSOR`)의 `FETCH`는 단순 질의에서도 행을 이진 형식으로 보냅니다(`RowDescription`의 형식 코드 1, 이진 형식이 있는 타입만). 방언이 그 문장에 `Stmt.binaryRows()`를 세우고 세션이 `Column.binary`로 넘깁니다. 이진으로 보낼 수 없는 값은 `22P03`입니다.
- `ErrorResponse`: `S`/`V`(ERROR, FATAL), `C`(SQLSTATE), `M`, 메시지가 그 줄을 가지면 `D`(DETAIL), `H`(HINT), `W`(CONTEXT)(엔진이 적은 자리에서 자름, [PostgreSQL 호환](postgres/differences.md)), 오프셋을 알면 `P`(질의 텍스트에서 1부터 센 문자 위치), 제약 위반처럼 오류가 어떤 객체의 것이면 PostgreSQL처럼 `s`(스키마), `t`(테이블), `c`(열), `d`(타입), `n`(제약). 이 이름들은 메시지를 읽은 것이 아니라 위반을 찾은 자리에서 적은 것이고(`ErrorInfo.Fields.names`), 스크립트, 확장 질의, `COPY`, `COMMIT`에서 검사하는 미룬 제약 모두 같습니다. `F`·`L`·`R`은 보내지 않습니다. 취소된 문장은 PostgreSQL처럼 "canceling statement due to user request"(`57014`). `NoticeResponse`는 세션의 경고(트랜잭션 밖의 `COMMIT`: `WARNING`)와 문장의 알림(`IF EXISTS`·`IF NOT EXISTS`가 건너뛴 것, `DROP SCHEMA ... CASCADE`가 함께 지운 것: `NOTICE`, [PostgreSQL 호환](postgres/differences.md))이고, `S`/`V`, `C`, `M`, 있으면 `D`, `H`, `W`입니다. 문장의 알림은 그 문장의 `CommandComplete` 앞에 나가고(확장 질의는 `Execute`마다), `SET client_min_messages = warning`이면 `NOTICE`를, `error`면 `WARNING`도 보내지 않습니다.
- 단순 질의는 이름 없는 문장과 포털을 지웁니다.

### 확장 질의

- `Parse`: 이름 있는 문장과 이름 없는 문장(새 `Parse`가 바꿈), 클라이언트가 준 매개변수 타입 OID(0이면 문장이 매긴 타입, 그것도 없으면 `text`). 문장이 매긴 타입은 PostgreSQL이 고르는 것입니다(`postgres/params.zig`): `varchar` 열과 비교하는 매개변수는 `text`(연산자가 `text`의 것), 그 열에 넣는 것은 `varchar`, `LIMIT`은 `bigint`, `WHERE $1`은 `boolean`, 함수의 인자는 함수의 매개변수 타입. 문장에 나오지 않는 번호(`$2`만 있는 문장의 `$1`)는 `42P18`입니다. 이미 있는 이름은 `42P05`. 캐스트한 매개변수(`$1::date`)는 그 타입입니다. 클라이언트가 준 타입은 문장을 컴파일할 때 그 매개변수의 타입입니다(`Session.prepareTyped()`, `Db.prepareTyped()`: `$1 >> $2`가 정수의 시프트인지 `inet`의 포함인지). 스키마가 바뀌어 다시 컴파일해도 그대로입니다. 다만 문자열 타입(`text`, `varchar` ...)과 `json`·`jsonb`의 선언은 값을 읽는 데만 쓰고 타입은 문장이 정합니다: 드라이버가 다른 타입의 값도 문자열로 선언해 보내기 때문입니다(PostgreSQL은 `integer = character varying`을 거절).
- `Bind`: 포털(이름 없는 것은 새 `Bind`가 바꿈). 매개변수는 텍스트 형식, 또는 이진 형식의 `bool`, `int2`, `int4`, `int8`, `float4`, `float8`, `numeric`(NBASE 10000), `bytea`, `text`/`varchar`/`bpchar`/`name`/`json`, `jsonb`, `uuid`, `oid`, `date`(2000-01-01부터의 일), `time`·`timestamp`·`timestamptz`(마이크로초), `timetz`(마이크로초와 서쪽으로 센 초), `interval`, `inet`·`cidr`(주소족, 길이, `cidr`인지, 주소의 바이트), `macaddr`·`macaddr8`과 그 배열(`int4[]` ...: 차원, 하한, 원소마다 그 타입의 이진 형식; 그 밖은 `0A000`). 텍스트 값은 매개변수의 타입으로 읽습니다: 정수, 실수, 불리언(`t`, `yes`, `on`, `1` ...), `bytea`(`\x` 16진수나 escape 형식, 오류의 문구와 SQLSTATE도 `byteain()`의 것)는 그 값으로, 나머지(`numeric`, 날짜·시각 ...)는 텍스트 그대로 바인딩하고 문장이 읽습니다(저장 함수, [타입을 읽는 코드 생성](architecture.md#타입을-읽는-코드-생성)). 읽을 수 없으면 `22P02`, 정수가 타입의 범위를 넘으면 `22003`. 결과 형식 코드는 텍스트와, 이진 매개변수와 같은 타입의 이진 형식입니다. 이진으로 보낼 수 없는 열(`int2vector` ...)을 이진으로 달라고 하면 `Bind`가 `0A000`으로 실패합니다. 0도 1도 아닌 형식 코드는 `22023`, 이진 값의 바이트가 타입보다 모자라면 `08P01`, 남거나 읽을 수 없으면 `22P03`입니다.
- `Describe`: 문장(`S`)은 `ParameterDescription`과 `RowDescription`(또는 `NoData`), 포털(`P`)은 그 형식 코드의 `RowDescription`. 프로토콜의 포털이 아닌 이름이면 그 이름의 커서(`DECLARE`)를 설명합니다: PostgreSQL에서 커서는 포털이고, psycopg 3는 서버 쪽 커서를 `DECLARE` 뒤에 이렇게 설명합니다(`FETCH FORWARD 0 FROM name`을 준비해 그 열을 보냄). 실행 전의 타입입니다([준비된 문장](#준비된-문장)): 식의 타입을 문장이 모르면 `text`입니다. FROM의 `generate_series()`, `unnest()`, `generate_subscripts()`, `_pg_expandarray()`의 열과 select 목록의 `unnest()`는 PostgreSQL처럼 인자의 타입을 따릅니다(`postgres/srftype.zig`).
- 열이 없는 질의(`SELECT;`, `SELECT FROM t`)는 PostgreSQL처럼 필드가 없는 `RowDescription`, 값이 없는 `DataRow`를 행마다 보냅니다(`Stmt.queryOfNoColumns()`).
- `Execute`: 행 수 제한이 있으면 그만큼 보내고 `PortalSuspended`, 다음 `Execute`가 이어 갑니다. 끝난 포털을 다시 실행하면 행 없이 `CommandComplete`. 나누어 실행한 `RETURNING`의 태그는 그 `Execute`가 보낸 행 수입니다(PostgreSQL과 같음). 실패한 트랜잭션의 규칙(`Session.admit()`)은 실행할 때 봅니다(`Bind`는 받음).
- `Close`, `Flush`, `Sync`. 확장 질의 메시지가 실패하면 `ErrorResponse`를 바로 내보내고(asyncpg는 `Sync` 대신 `Flush`를 보내고 오류를 기다림) `Sync`까지 메시지(단순 질의 포함, PostgreSQL과 같음)를 버립니다.
- 암묵적 트랜잭션: 트랜잭션 밖의 `Execute`들은 세션의 암묵적 트랜잭션에서 돌고 `Sync`에서 커밋됩니다(`Session.sync()`). 실패하면 그 앞의 실행도 롤백됩니다. 포털은 트랜잭션이 끝날 때 없어집니다: 트랜잭션 밖이면 `Sync`마다, `BEGIN` 안이면 `COMMIT`/`ROLLBACK`까지 삽니다(PostgreSQL의 holdable이 아닌 포털).
- 같은 문장의 포털이 둘 이상 동시에 있으면 두 번째부터는 문장을 다시 준비합니다. 문장을 닫아도 그 포털은 계속 실행할 수 있습니다.

### COPY

`COPY {테이블 [(열)] | (질의)} {FROM STDIN | TO STDOUT} [옵션]`을 단순 질의와 확장 질의에서 받습니다. psql의 `\copy`, psycopg의 `cursor.copy()`, asyncpg의 `copy_records_to_table()`이 이것을 씁니다.

- 방언(`src/dialect/postgres/copy.zig`)은 문장을 행이 나갈 질의나, 한 줄의 필드를 매개변수로 받는 `INSERT` 하나로 컴파일하고 형식과 옵션을 `Stmt.copy()`에 남깁니다. 서버는 `CopyInResponse`/`CopyOutResponse` 뒤에 `CopyData`를 읽어 줄마다 그 `INSERT`를 실행하거나, 행마다 `CopyData`를 보냅니다. 데이터를 나르는 것은 연결의 주인이므로 `Db.carryCopies()`를 부른 연결에서만 컴파일됩니다(그 밖에는 `0A000`).
- 형식: 텍스트, `csv`, `binary`. 옵션: `FORMAT`, `DELIMITER`, `NULL`, `HEADER [match]`, `QUOTE`, `ESCAPE`, `FORCE_QUOTE`, `FORCE_NOT_NULL`, `FORCE_NULL`, `ENCODING`(UTF8), `FREEZE`(효과 없음), `ON_ERROR stop`, `LOG_VERBOSITY`, 그리고 9.0 이전의 문법(`COPY t FROM STDIN CSV HEADER`). 옵션의 검사와 오류는 PostgreSQL의 것입니다.
- `COPY FROM` 하나는 통째로 성공하거나 실패합니다. 트랜잭션 밖이면 서버가 연 트랜잭션에서 돌고 커밋한 뒤에 `COPY n`을 보냅니다. 오류의 `CONTEXT`는 PostgreSQL처럼 줄과 열을 알립니다(`COPY t, line 2, column a: "x"`). 값의 오류를 `INSERT`가 낼 때는 그 줄의 값을 열의 타입으로 하나씩 캐스트해 보고 열을 찾습니다. `CopyFail`은 `57014`입니다. 실패한 뒤에 오는 `CopyData`/`CopyDone`은 버립니다.
- PostgreSQL과 다른 점: 서버의 파일과 프로그램(`COPY t FROM '/file'`, `PROGRAM`), `COPY FROM ... WHERE`, `ON_ERROR ignore`, `DEFAULT`는 `0A000`입니다. 외래 키는 줄마다 검사하므로, 자기 테이블을 참조하는 행은 참조되는 행 뒤에 와야 합니다(PostgreSQL은 `COPY`가 끝날 때 검사).

### pg_dump 복원

PostgreSQL 18의 `pg_dump`가 텍스트 형식으로 쓴 것을 psql로 넣습니다.

```sh
pg_dump --no-privileges app > app.sql
xqlite serve app.db --pg 5433 &
psql -h 127.0.0.1 -p 5433 -v ON_ERROR_STOP=1 -f app.sql
```

- 테이블, 기본 키·`UNIQUE`·CHECK·외래 키, 시퀀스와 `serial`·정체성 열, 인덱스, 뷰, 스키마, `public`의 열거형, 주석, `COPY`의 데이터가 들어갑니다. `OWNER TO`는 효과가 없습니다.
- 방언이 지원하지 않는 것(함수, 트리거, 도메인, `GRANT`, 파티션, `public` 밖의 열거형 ...)이 든 덤프는 그 문장에서 실패합니다([차이점](postgres/differences.md)).
- 자기 테이블을 참조하는 외래 키도 됩니다. `pg_dump`는 데이터를 넣은 뒤에 외래 키를 더합니다.
- 확인은 `tools/dialect/pg-dump-cases.txt`가 합니다. PostgreSQL 18이 쓴 덤프 하나를 두 서버에 복원하고 그 뒤의 `SELECT`와 `INSERT`까지 비교합니다.

### 알림과 advisory lock

`LISTEN`/`NOTIFY`와 `pg_advisory_*`는 서버의 세션 사이의 일입니다. 엔진에는 인터페이스(`xqlite.pg_peers.Peers`, `Db.setPeers()`)만 있고, 그것을 구현하는 것은 `pg.Protocol`에 하나 있는 `Hub`(`pg/Hub.zig`)입니다. 문장과 함수가 하는 일은 [PostgreSQL 호환](postgres/features.md#24-트랜잭션과-세션)에 있습니다.

- 뮤텍스 하나가 허브를 지킵니다. 보고 고치는 동안만 잡고, 메시지를 읽고 쓰거나 문장을 돌리거나 기다리는 동안에는 잡지 않습니다.
- **알림**: 커밋된 알림은 커밋한 순서의 큐 하나에 들어가고, 듣는 세션마다 큐 안의 자리가 있습니다. 모두가 지나간 앞부분은 지웁니다. `NotificationResponse`(`A`: 보낸 세션의 pid, 채널, 내용)는 PostgreSQL처럼 트랜잭션 사이에만 나갑니다.
  - 트랜잭션 밖의 `ReadyForQuery` 바로 앞에서는 세션의 태스크가 씁니다. 자기가 보낸 알림과 트랜잭션 동안 쌓인 알림이 여기서 나갑니다.
  - 태스크가 클라이언트의 다음 메시지를 기다리는 동안에는 세션의 **푸셔**(처음 `LISTEN`할 때 띄우는 태스크)가 조건 변수로 깨어나 씁니다. 주기적으로 확인하지 않습니다. 소켓의 writer는 태스크가 기다리는 동안만 푸셔의 것이고, 메시지가 오면 푸셔가 쓰던 메시지를 끝낸 뒤 돌려받으므로 둘이 섞이지 않습니다.
  - 알리는 세션은 다른 세션의 소켓에 쓰지 않습니다. 그래서 읽지 않는 클라이언트는 자기 푸셔만 잡습니다.
  - 읽지 않는 클라이언트나 끝나지 않는 트랜잭션이 듣고 있으면 그 자리부터 큐가 쌓입니다. 큐와 아직 커밋하지 않은 알림을 합쳐 128MiB까지이고(`Hub.queue_limit`), 넘으면 `NOTIFY`가 `54000: too many notifications in the NOTIFY queue`입니다. `pg_notification_queue_usage()`가 찬 비율입니다.
- **advisory lock**: 키마다 쥔 세션들과 온 순서의 대기열이 있습니다. 기다림은 데이터베이스의 트랜잭션을 새로 열지 않고, 조건 변수에서 기다리므로 다른 연결을 막지 않습니다. 다음 중 하나로 끝납니다.
  - 잠금을 얻음. `lock_timeout`이 지남(`55P03`). `CancelRequest`(`57014`). 서버가 멈춤.
  - 클라이언트가 떠남: 실제로 기다리는 동안에만 태스크 하나가 소켓을 미리 읽습니다. 읽은 것은 연결의 버퍼에 남아 나중에 처리됩니다. 클라이언트가 기다리는 동안 버퍼보다 많이 보내 두었으면 떠난 것을 알지 못합니다.
  - 교착: 1초(PostgreSQL의 `deadlock_timeout` 기본값) 기다린 뒤 한 번 검사합니다. 대기열의 순서를 바꿔 풀리면 바꾸고, 아니면 검사한 세션이 `40P01: deadlock detected`입니다(DETAIL에 서로 기다리는 세션들). 둘이 쥔 잠금을 서로 올리려는 교착은 기다리지 않고 바로 알립니다.
  - 데이터베이스 파일의 쓰기 잠금이 낀 교착: 쓴 트랜잭션이 advisory lock을 기다리는데, 그것을 쥔 세션이 쓰려고 파일을 기다리는 경우입니다. 엔진의 busy 처리기가 파일을 기다린다고 허브에 알리고(`Peers.fileWait`), 쓴 쪽이 1초 뒤 다시 검사해 `40P01`로 실패합니다. 그 트랜잭션이 끝나면 다른 쪽이 씁니다(PostgreSQL과 같은 결과).
- 세션이 끝나면 열린 트랜잭션을 롤백하고, 잠금을 모두 놓고, 채널과 큐의 자리를 지웁니다. 마지막 세션이 떠나면 허브는 비어 있습니다.

### 값과 타입

- 열의 타입 OID: `boolean` 16, `int1`/`int2` 21, `int4` 23, `int8` 20, `float4` 700, `float8` 701, `numeric` 1700, `text` 25, `varchar` 1043, `char` 1042(`bpchar`), `bytes` 17(`bytea`), `date` 1082, `time` 1083, `time_tz` 1266, `timestamp` 1114, `timestamp_tz` 1184, `interval` 1186, `uuid` 2950, `json` 114, `jsonb` 3802, 모름은 `text` 25. 배열은 원소 타입의 배열 OID입니다(`pg_type.typarray`: `bool[]` 1000, `int2[]` 1005, `int4[]` 1007, `text[]` 1009, `varchar[]` 1015, `int8[]` 1016, `float8[]` 1022, `numeric[]` 1231, `jsonb[]` 3807 ...; 원소 타입을 모르는 배열(`name[]`)은 `text[]`). 열거형과 그 배열은 데이터베이스의 `pg_type`에 있는 OID이고(`pg/usertypes.zig`, typlen 4와 -1), 이진 형식은 레이블의 텍스트입니다. 매개변수에 레이블이 아닌 값이 오면 `Bind`가 `22P02`로 실패합니다. typmod(배열은 원소의 것): `varchar(n)`/`char(n)`은 n+4, `numeric(p,s)`는 ((p<<16)|s)+4, 시각·타임스탬프는 소수 자릿수, 그 밖은 -1. 카탈로그의 `name`과 `"char"` 열은 19와 18입니다(asyncpg는 `pg_type.typtype`을 `b'e'`와 비교해 열거형을 알아봄).
- `RowDescription`의 테이블 OID와 열 번호: 열이 테이블, 뷰, 구체화된 뷰의 열을 그대로 읽으면 그 릴레이션의 `pg_class.oid`와 `pg_attribute.attnum`이고(`Stmt.columnSource()`, `Db.relationOid()`), 식과 집합 연산의 열은 0입니다. 서브쿼리와 `WITH` 질의를 지나 읽은 열은 원래 테이블의 것이고, 뷰를 지나 읽은 열은 뷰의 것입니다. `RETURNING`과 커서의 `FETCH`도 같습니다. pgjdbc가 갱신할 수 있는 `ResultSet`과 `getTableName()`에 씁니다. 0으로 남는 것: 시스템 카탈로그의 열, `MERGE`와 데이터 변경 `WITH`의 `RETURNING`. PostgreSQL과 달리 `id::int`처럼 타입이 같은 캐스트도 0이고, OID는 이름에서 나오므로 테이블의 이름을 바꾸면 바뀝니다.
- 텍스트 형식의 값: `xqlite.display.text()`가 아는 것은 그것(`t`/`f`, `numeric(p,s)`의 s자리, `timestamptz`는 세션의 시간대와 그 시차), 정수는 십진수, 실수는 PostgreSQL의 float8 텍스트(되읽으면 같은 값인 가장 짧은 자릿수, 지수 -4..14는 고정 소수점: `100`, `0.1`, `1e+20`, `NaN`, `Infinity`; `real` 열은 float4의 자릿수), 블롭은 `\x`와 16진수, NULL은 길이 -1.
- 배열의 값은 PostgreSQL의 텍스트(`{1,2}`, `{t,NULL}`, `[0:1]={1,2}`)이고 텍스트 형식은 그대로, 이진 형식은 그 텍스트를 읽어 원소마다 원소 타입의 이진 형식으로 씁니다. 이진으로 받은 배열 매개변수는 같은 텍스트가 되어 바인딩됩니다.
- 이진 형식의 값은 열의 타입으로 바꿉니다(SQLite는 어느 열에나 어느 값이든 저장하므로). 바꿀 수 없으면(정수 열의 `'abc'`) 그 `Execute`가 `22P03`으로 실패합니다.
- `pg_catalog.format_type(oid, typmod)`는 PostgreSQL 방언의 함수입니다(이 OID들의 이름). psql의 `\gdesc`가 씁니다.
- 방언의 시스템 카탈로그(`pg_type`, `pg_attribute.atttypid` ...)도 같은 OID를 씁니다(둘 다 `src/sql/pg_types.zig`의 `ofType()`·`typeMod()`이고, 배열 타입이 카탈로그의 `pg_type.typarray`와 같은지 테스트가 봄). 카탈로그의 `oid` 열은 `oid` 26, `int2vector`·`oidvector` 열은 22·30입니다. [PostgreSQL 호환](postgres/features.md#42-시스템-카탈로그-및-뷰).
- 세션은 `generate_series()`(셸과 같은 `ext/series.zig`)를 등록합니다. psql의 `\d`가 씁니다.

### PostgreSQL과 다른 점

- TLS, GSSAPI, 채널 바인딩이 없습니다. 비밀번호는 서버에 하나입니다(사용자별 비밀번호, `pg_hba.conf` 같은 규칙 없음).
- `COPY`는 클라이언트와만 주고받습니다([COPY](#copy)). 함수 호출 프로토콜(`FunctionCall`)은 `0A000`입니다.
- 알림과 advisory lock은 서버 프로세스 하나 안에서만 통합니다. 같은 파일을 연 다른 `xqlite serve`나 내장 연결과는 나누지 않습니다. 데이터베이스 이름이 달라도 파일이 하나이므로 함께 씁니다. `pg_locks`에는 advisory lock만 있습니다.
- advisory lock과 얽힌 교착에서 데이터베이스 쪽의 잠금은 행이 아니라 파일의 쓰기 잠금입니다. 그래서 PostgreSQL에서는 교착이 아닌 것(서로 다른 행을 고치는 두 세션)도 교착일 수 있습니다. `deadlock_timeout` 설정은 없습니다(늘 1초).
- `SET client_encoding`은 `UTF8`(과 변환이 없는 `SQL_ASCII`)만, `SET DateStyle`은 `ISO`와 필드의 순서(`MDY`, `DMY`, `YMD`)만 받습니다. 다른 인코딩과 형식은 바꾼 척하지 않고 `0A000`으로 거절합니다. 순서에 따라 뜻이 달라지는 날짜(`01/02/2020`)는 어느 순서에서도 읽지 않습니다(`22007`).
- 동작에 쓰지 않는 설정(`default_transaction_read_only` ...)은 바뀌어도 `ParameterStatus`로 다시 알리지 않습니다. 시작할 때의 값은 off입니다. `TimeZone`은 시작할 때의 `TimeZone`이나 `options`를 따르고(모르는 이름이면 접속을 `22023`으로 거절) 바뀌면 알립니다.
- 여러 문장의 단순 질의는 문장마다 읽습니다. PostgreSQL은 텍스트 전체를 먼저 파싱하므로 뒤 문장에 구문 오류가 있으면 아무것도 돌리지 않지만, 여기서는 앞 문장이 돌고 그 결과를 보낸 뒤에 오류가 납니다. 암묵적 트랜잭션이면 앞 문장은 롤백되지만, 스크립트 안의 `COMMIT`까지는 남습니다.
- `Bind`는 상수식을 계산하지 않으므로 `SELECT 1/0`의 오류는 `Execute`에서 납니다(PostgreSQL은 계획할 때인 `Bind`). `EXPLAIN`의 열은 `QUERY PLAN` 하나가 아니라 SQLite의 네 열입니다. 매개변수는 32766개까지입니다(PostgreSQL은 65535개).
- 실행 전의 열 타입(`Describe`)은 문장이 매긴 타입입니다. 문장이 모르는 식(SQLite 테이블의 열을 쓰는 식, 규칙이 없는 함수)은 `text`로 알리고, 단순 질의에서는 첫 행의 값으로 정합니다.
- 단순 질의의 문장이 하나뿐이면 암묵적 트랜잭션을 열지 않습니다(SQLite의 자동 커밋과 같음).
- SQL 수준의 `PREPARE`/`EXECUTE`/`DECLARE CURSOR`는 방언의 일입니다([PostgreSQL 호환](postgres/features.md)). `EXECUTE`의 태그는 실행한 문장의 것입니다(`Stmt.command()`).
- `Config.reuse_address`(기본 꺼짐)를 켜면 서버가 닫은 연결이 `TIME_WAIT`로 잡고 있는 포트를 바로 다시 씁니다(`SO_REUSEADDR`). Zig 표준 라이브러리가 `SO_REUSEPORT`도 함께 켜서, 같은 포트에 띄운 둘째 서버가 실패하지 않고 클라이언트를 나눠 받으므로 기본으로는 끕니다. 그래서 재시작 직후에는 `address in use`로 잠시 실패할 수 있습니다.

## xqlite serve

```sh
xqlite serve DB [--pg PORT] [--mysql PORT] [--host ADDR] [--max-connections N] [--user NAME] [--password PW] [--auth METHOD] [--database NAME]
```

- `--pg PORT`(PostgreSQL v3, postgres 방언)와 `--mysql PORT`(MySQL/MariaDB 프로토콜, mariadb 방언) 중 하나 이상을 줍니다. 둘 다 주면 같은 DB 파일에 두 `Server(Protocol)`가 동시에 받습니다(같은 `--host`, 포트는 달라야 함). 한 프로토콜의 리슨이 실패하면 아무것도 띄우지 않고 1로 끝납니다.
- 방언이 빠진 빌드에서는 그 프로토콜을 띄우지 않고 오류로 끝납니다(`--pg`와 `--mysql`이 같은 규칙, [구조](#구조)).

- `DB`는 없으면 만듭니다. 시작할 때 한 번 열어 보고, 열리지 않으면 바로 실패합니다.
- `--host`: 기본 `127.0.0.1`. 컨테이너나 다른 호스트의 클라이언트에는 `0.0.0.0`. IP 주소만 받습니다.
- `--password`가 없으면 `$XQLITE_PASSWORD`를 씁니다(프로세스 목록에 비밀번호가 보이지 않도록). 비밀번호가 있으면 기본 인증은 `scram-sha-256`, 없으면 `trust`입니다. `--auth`가 `trust`가 아닌데 비밀번호가 없으면 오류입니다. 비밀번호는 로그에 쓰지 않습니다.
- `--user`와 `--password`는 두 프로토콜에 같이 씁니다(사용자 하나, 비밀번호 하나). `--auth`는 PostgreSQL의 방법을 고릅니다. MySQL에는 `mysql_native_password`뿐이라, 인증이 `trust`가 아니면(비밀번호가 있으면) MySQL 클라이언트도 그 비밀번호로 `mysql_native_password` 검사를 받고(`caching_sha2_password` 등으로 온 클라이언트는 AuthSwitch), `trust`이면 MySQL도 비밀번호를 보지 않습니다. `--database`는 PostgreSQL만의 것입니다(MySQL 핸드셰이크의 데이터베이스는 `USE`).
- `--max-connections`는 프로토콜마다의 한도이고, 로그인한 클라이언트를 셉니다(서버마다 레지스트리가 따로 있음). 연결 id(MySQL의 `CONNECTION_ID()`, `KILL`)도 프로토콜마다 따로 셉니다.
- 시작하면 표준 오류에 `xqlite serve: listening on 0.0.0.0:5432 (postgres, auth scram-sha-256) for app.db`, `xqlite serve: listening on 0.0.0.0:3306 (mysql, mysql_native_password) for app.db`를 씁니다. SIGINT(Ctrl-C)나 SIGTERM을 받으면 받기를 멈추고 연결을 모두 취소한 뒤(세션은 닫혀 열린 트랜잭션은 롤백) 0으로 끝납니다. 시그널은 스레드가 생기기 전에 막고 `sigwait()`로 기다립니다.
- 다른 프로토콜(TDS)은 같은 옵션 파서에 플래그 하나와 `Listeners`(`src/cli/serve.zig`)에 `Server(Protocol)` 하나를 더해 함께 돌립니다.

psql로 확인한 것(`postgres:16-alpine`의 psql 16, macOS podman에서 `host.containers.internal`):

```sh
xqlite serve app.db --pg 15432 --host 0.0.0.0
podman run --rm postgres:16-alpine psql "host=host.containers.internal port=15432 user=u dbname=x sslmode=disable" -c "SELECT 1"
```

- 메타 명령: `\d`, `\dt`, `\di`, `\dv`, `\ds`, `\dn`, `\df`, `\dT`, `\l`, `\du`, `\dt+`의 출력이 PostgreSQL 16과 같은 모양입니다(스키마·이름·종류·소유자, `\dt+`의 Persistence·Access method·Description). `\d 테이블`(열·타입·기본값·`generated always as identity`, 인덱스, CHECK, 외래 키, Referenced by), `\d 뷰`, `\d 인덱스`, `\d 시퀀스`(Owned by)는 PostgreSQL 16의 출력과 같았습니다. psql이 함께 보내는 정책 질의의 `array(...)`·`= any(...)`, 발행 질의의 배열 첨자, `\d+ 테이블`의 `unnest()`도 방언이 읽습니다([PostgreSQL 호환](postgres/features.md#32-배열-연산자)).
- 여러 문장(`\;`), 오류와 위치(`LINE 1: ... ^`), `BEGIN`/실패/`25P02`/`ROLLBACK`, 트랜잭션 밖 `COMMIT`의 경고, `\gdesc`(Parse/Describe와 `format_type()`), `\bind ... \g`(확장 질의), `bytea`·`jsonb`·`numeric(10,2)`·`timestamptz`의 값, `SET`/`SHOW`, `COPY`와 `\copy`, `timeout -s INT`로 보낸 psql의 취소 요청, SCRAM-SHA-256(`sslmode=prefer channel_binding=prefer` 포함)·MD5·틀린 비밀번호·없는 사용자.

## 테스트

- 각 파일의 단위 테스트: 방언별 선언 타입, 방언별 오류 문구, 명령 분류, 세션 이벤트와 PostgreSQL의 실패한 트랜잭션, 레지스트리.
- 세션: 암묵적 트랜잭션(실패가 앞의 문장을 롤백, `BEGIN`이 트랜잭션을 넘겨받음, 트랜잭션 밖 `COMMIT`의 경고), 준비된 문장(실행 전의 매개변수·열 타입, 몇 행씩 실행, 둘 이상의 문장·컴파일 실패·빈 문장, 실패한 트랜잭션에서의 준비와 실행, 스키마 변경 뒤 다시 설명, 첫 행으로 정하는 모르는 식의 타입).
- `src/server/pg/test.zig`: 테스트 안의 최소 PostgreSQL 클라이언트(startup, 인증 교환, 메시지마다 한 줄의 기록)로 루프백 서버를 확인합니다. startup과 `ParameterStatus`, 여러 문장의 단순 질의와 값의 텍스트(`numeric(10,2)`, 불리언, `bytea`, `float8`), 빈 질의, 오류 위치(문자 단위), 암묵적 트랜잭션의 롤백, ReadyForQuery의 `I`/`T`/`E`, 확장 질의(문장 설명, 행 수 제한과 `PortalSuspended`, 이진 매개변수와 결과, 클라이언트의 OID, `Sync`까지 건너뛰기, 이름 없는 빈 문장, `Close`, 트랜잭션 안에서 `Sync`를 넘는 포털), 여러 클라이언트의 트랜잭션이 서로 기다리는 것과 스냅숏(`40001`, `NOWAIT`, 기다리는 중의 취소), 읽기 전용 트랜잭션과 그 설정, `CancelRequest`, cleartext·MD5·SCRAM-SHA-256과 틀린 비밀번호·없는 사용자, 배열(텍스트와 이진 형식의 값, `ParameterDescription`·`RowDescription`의 배열 OID, `= ANY($1)`의 매개변수), 카탈로그와 설정(`ParameterStatus`·`SHOW server_version`·`version()`의 릴리스, `SET`이 바꾼 `IntervalStyle`·`standard_conforming_strings`의 `ParameterStatus`, 클라이언트가 준 데이터베이스 이름, `RESET`의 태그와 시작 값, `regclass`와 `pg_class.oid`, `pg_attribute.atttypid`가 RowDescription의 OID와 같은지, `INTEGER PRIMARY KEY`와 비교한 매개변수의 `int4`), 알림(쉬는 세션과 트랜잭션 안의 세션, 롤백과 세이브포인트, 읽지 않는 클라이언트와 큐의 한도)과 advisory lock(기다림, 교착(파일의 쓰기 잠금이 낀 것도), 취소, 떠난 클라이언트, 멈추는 서버). `pg/auth.zig`는 RFC 7677의 예(클라이언트 증명과 서버 서명)로 SCRAM을 확인합니다.
- `src/server/test.zig`: 루프백 TCP로 실제 서버를 띄우고 테스트용 줄 프로토콜(한 줄에 스크립트 하나, 이벤트마다 한 줄)로 확인합니다. 두 클라이언트가 같은 DB를 보는지, 세 번째 클라이언트의 취소가 끝없는 재귀 CTE를 멈추는지(`57014`), 그 뒤에도 세션이 계속 쓰이는지 봅니다.
- `src/server/mysql/test.zig`: MySQL 프로토콜([MySQL 프로토콜의 테스트](#mysql-프로토콜의-테스트)).

## MySQL 프로토콜

`src/server/mysql/`의 `mysql.Protocol`은 MySQL/MariaDB 클라이언트·서버 프로토콜입니다(`Server(mysql.Protocol)`). 세션은 MariaDB 방언입니다. `mariadb`·`mysql` 클라이언트, libmariadb·Connector/J 같은 드라이버가 쓰는 프로토콜 4.1(핸드셰이크 v10)을 말합니다.

```zig
var proto: server.mysql.Protocol = .{ .user = "app", .password = "secret" };
defer proto.deinit(gpa);
var srv = try server.Server(server.mysql.Protocol).init(io, gpa, &proto, .{
    .address = try .parse("0.0.0.0", 3306),
    .path = "app.db",
});
defer srv.deinit();
try srv.run(); // 취소될 때까지
```

| 필드 | 뜻 |
| --- | --- |
| `user` | 받는 사용자. null이면 아무 이름이나 받습니다. |
| `password` | `mysql_native_password`의 비밀번호. null이면 클라이언트가 보낸 것을 보지 않고 받습니다(로컬 개발용). |
| `dialect` | 세션의 방언. 기본은 MariaDB, MariaDB 방언 없이 빌드하면(`-Ddialects=none` ...) SQLite 방언입니다. 프로토콜은 그대로이고 SQL만 SQLite입니다. |
| `version` | 핸드셰이크의 서버 버전. 기본 `11.8.0-MariaDB-xqlite`(MariaDB 클라이언트는 `MariaDB`를 찾습니다). `SELECT VERSION()`은 방언의 `11.8.0-MariaDB-xqlite-3.54.1`입니다. |

`xqlite serve DB --mysql 3306`으로 띄웁니다([xqlite serve](#xqlite-serve)).

| 파일 | 내용 |
| --- | --- |
| `Protocol.zig` | 공유 상태(인증 설정, KILL을 위한 연결 목록, `COM_STATISTICS`의 숫자)와 `serve()` |
| `Handler.zig` | 한 클라이언트: 핸드셰이크, 인증, 명령, 결과 집합과 OK/EOF/ERR, `KILL` |
| `prepared.zig` | 준비된 문장(`COM_STMT_*`): `Session.Prepared`를 문장 id로 보관, 이진 매개변수, `SEND_LONG_DATA` |
| `columns.zig` | 열 정의(타입, 플래그, 길이), 텍스트 행과 이진 행의 값 |
| `errors.zig` | ERR 패킷의 오류 번호와 SQLSTATE |
| `packet.zig`, `consts.zig`, `auth.zig` | 패킷(3바이트 길이, 순서 번호, 16MB 분할), 상수, `mysql_native_password` |

### 연결과 인증

- 인증이 끝나면 세션을 엽니다(`Connection.openSession()`). 연결 id는 그 전에 레지스트리가 정한 것이고(`Connection.id`, 핸드셰이크가 알림) MariaDB 방언의 `CONNECTION_ID()`도 이 값입니다. 연결 수를 넘으면 OK 대신 ERR 1040 `Too many connections`, DB를 열 수 없으면 ERR 1105입니다. 로그인 전의 패킷은 128KB까지입니다.
- 능력 플래그: `PROTOCOL_41`, `SECURE_CONNECTION`, `PLUGIN_AUTH`, `PLUGIN_AUTH_LENENC_CLIENT_DATA`, `CONNECT_WITH_DB`, `CONNECT_ATTRS`(받고 버림), `TRANSACTIONS`, `MULTI_STATEMENTS`, `MULTI_RESULTS`, `PS_MULTI_RESULTS`, `DEPRECATE_EOF`, `FOUND_ROWS`, `LONG_FLAG`, `INTERACTIVE`. SSL, 압축, `LOCAL INFILE`, 세션 추적, 쿼리 속성, MariaDB 확장 능력은 없습니다. 4.1 이전 프로토콜과 SSL 요청은 ERR 1043입니다.
- 문자 집합은 언제나 utf8mb4(`utf8mb4_general_ci`, 45)입니다. 클라이언트가 고른 문자 집합은 보지 않습니다.
- 인증은 `mysql_native_password`입니다(SHA1 스크램블, 20바이트). 다른 플러그인으로 온 클라이언트(`caching_sha2_password`, `client_ed25519`)는 `password`가 있으면 AuthSwitchRequest로 `mysql_native_password`로 바꿉니다. 틀린 사용자·비밀번호는 ERR 1045 `Access denied for user 'u'@'%' (using password: YES)`입니다.
- 핸드셰이크의 데이터베이스는 `USE`처럼 고릅니다. 없으면 ERR 1049이고 연결이 끝납니다.

### 명령

| 명령 | 동작 |
| --- | --- |
| `COM_QUERY` | `Session.run()`으로 스크립트를 문장마다 실행합니다. 결과가 있는 문장은 텍스트 결과 집합, 없는 문장은 OK, 실패는 ERR이고 스크립트는 거기서 멈춥니다. 빈 질의는 ERR 1065. |
| `COM_INIT_DB` | ``USE `db` ``를 실행합니다. |
| `COM_PING`, `COM_QUIT` | OK, 연결 끝. |
| `COM_STATISTICS` | `Uptime: … Threads: … Questions: …` 문자열(`mariadb-admin status`). |
| `COM_PROCESS_KILL` | `KILL CONNECTION n`. |
| `COM_SET_OPTION` | 한 `COM_QUERY`의 여러 문장 켜기·끄기. EOF로 답합니다. |
| `COM_RESET_CONNECTION` | 트랜잭션 롤백, 준비된 문장 닫기, MariaDB 세션(sql_mode, autocommit, 사용자 변수, 현재 데이터베이스, 경고)을 기본값으로. |
| `COM_FIELD_LIST` | 테이블의 열 정의(기본값은 NULL)와 EOF. 테이블이 없으면 ERR. |
| `COM_STMT_PREPARE`, `_EXECUTE`, `_SEND_LONG_DATA`, `_RESET`, `_CLOSE` | [준비된 문장](#준비된-문장). |
| `COM_STMT_FETCH` | 커서가 없으므로 ERR 1235. |
| `COM_CHANGE_USER`, `COM_SHUTDOWN`, 그 밖 | ERR(1235, 1227, 1047). |

- 여러 문장: 각 결과의 마지막 패킷(OK, 또는 결과 집합 끝의 EOF/OK)은 다음 이벤트가 올 때까지 보내지 않고 기다렸다가, 뒤에 결과가 더 있으면 `SERVER_MORE_RESULTS_EXISTS`를 붙여 보냅니다. 문장이 실패하면 앞 결과에 이 플래그가 붙고 ERR이 마지막입니다(MariaDB와 같음). 클라이언트가 `MULTI_STATEMENTS`를 켜지 않았으면 두 번째 문장이 있는 질의는 아무것도 실행하지 않고 ERR 1064입니다. 두 번째 문장은 엔진이 나누는 대로 찾습니다. MariaDB 방언에서는 방언의 렉서(`mariadb/lexer.zig`의 `secondStatement()`)로 `;` 뒤의 첫 토큰을 찾으므로 세션의 `sql_mode`(`NO_BACKSLASH_ESCAPES`, `ANSI_QUOTES`)와 실행 주석(`/*! ... */`, `/*M!NNNNN ... */`. 버전이 우리보다 높으면 주석)이 파서와 같습니다. 다른 방언(MariaDB가 빌드되지 않았을 때의 SQLite 방언)에서는 첫 문장을 컴파일해 보고 그 뒤에 문장이 있는지 봅니다(트리거 본문의 `;`는 나누지 않음).
- `DEPRECATE_EOF`가 없으면 열 정의 뒤와 결과 집합 끝에 EOF 패킷을, 있으면 결과 집합 끝에 헤더가 `0xFE`인 OK 패킷을 보냅니다.
- OK 패킷: 바뀐 행 수는 `Complete.changes`, 마지막 삽입 id는 `INSERT`가 행을 넣었을 때의 `Complete.last_insert_id`(여러 행이면 마지막 행의 id, `LAST_INSERT_ID()`와 같음), 경고 수는 MariaDB 세션의 경고 수입니다(`SET sql_mode=''` 뒤의 잘린 값 → `warnings=1`, `SHOW WARNINGS`). 상태 플래그는 세션의 `@@autocommit`이 켜져 있으면 `AUTOCOMMIT`, 트랜잭션 안이면 `IN_TRANS`, `NO_BACKSLASH_ESCAPES` 모드면 `NO_BACKSLASH_ESCAPES`(클라이언트의 문자열 이스케이프가 이것을 봅니다)입니다. 상태와 경고 수는 그 문장이 끝났을 때의 것입니다.
- `UPDATE`의 바뀐 행 수는 SQLite처럼 조건에 맞은 행 수입니다(`FOUND_ROWS`의 뜻). 값이 같아 바뀌지 않은 행도 셉니다.

### KILL

MariaDB 방언에는 `KILL`이 없으므로 프로토콜이 `COM_QUERY`의 텍스트를 먼저 봅니다. 질의 전체가 `KILL [HARD | SOFT] [CONNECTION | QUERY] n [;]`이면 세션에 넘기지 않고 직접 실행합니다.

- `KILL QUERY n`: 연결 n의 실행 중인 문장을 멈춥니다(`Registry.cancel()`). 그 문장은 ERR 1317 `Query execution was interrupted`(70100)로 실패하고 연결은 계속 쓰입니다. 문장 사이에 온 취소는 다음 문장을 멈추지 않습니다([취소와 세션 목록](#취소와-세션-목록)).
- `KILL [CONNECTION] n`, `COM_PROCESS_KILL`: 문장을 멈추고 연결 n의 소켓을 닫습니다(`shutdown`). 그 클라이언트는 `Lost connection`을 봅니다.
- 없는 연결은 ERR 1094 `Unknown thread id: n`. 자기 연결의 `KILL QUERY`는 ERR 1317, `KILL CONNECTION`은 ERR 1927 뒤 연결 끝입니다. `KILL QUERY ID n`(질의 id)과 `KILL USER`는 없습니다.
- 사용자 구분이 없으므로 어느 연결이든 다른 연결을 멈출 수 있습니다.

### 열과 값

열 정의(ColumnDefinition41)는 세션의 `Column`에서 만듭니다.

- catalog `def`. schema·table·org_table·org_name은 열의 출처(`Column.origin`)이고, 표현식은 비어 있습니다. `CREATE DATABASE sales`의 테이블(main의 `"sales.o"`)은 schema `sales`, table `o`입니다. table은 별칭이 아니라 테이블 이름입니다.
- 타입은 `types.Logical`에서, `Logical`이 구분하지 않는 것은 선언 타입의 텍스트에서 정합니다.

| xqlite | MySQL 타입 | 문자 집합 |
| --- | --- | --- |
| `boolean`, `int1` / `int2` / `int4` / `int8` | `TINY` / `SHORT` / `LONG` / `LONGLONG`(`MEDIUMINT`는 `INT24`) | binary |
| `float4` / `float8` | `FLOAT` / `DOUBLE`(decimals 31) | binary |
| `numeric(p,s)` | `NEWDECIMAL`(decimals s, 길이 p + 부호 + 소수점) | binary |
| `varchar(n)` / `char(n)`, `uuid` | `VAR_STRING` / `STRING`(길이 4n) | utf8mb4 |
| `text`, `json`(`longtext`) | `BLOB`(`TEXT` 65535, `LONGTEXT` 4294967295 ...) | utf8mb4 |
| `bytes` | `BLOB`, `VARBINARY`는 `VAR_STRING`, `BINARY`는 `STRING` | binary |
| `date` / `time` / `timestamp` | `DATE` / `TIME` / `DATETIME`(`TIMESTAMP`와 시간대 있는 것은 `TIMESTAMP`), decimals는 초의 자릿수 | binary |
| `YEAR`, `BIT(n)`, `ENUM`, `SET` | `YEAR`, `BIT`, `STRING` + `ENUM_FLAG`/`SET_FLAG` | |
| 모름, `interval`, 문자열·바이트 표현식 | `VAR_STRING` | |

- 플래그: 숫자는 `NUM`·`BINARY`, `UNSIGNED`·`ZEROFILL`(선언 타입), BLOB은 `BLOB`, 테이블 열이면 `Db.columnConstraints()`로 `NOT_NULL`(PRIMARY KEY 포함), `PRI_KEY`, `AUTO_INCREMENT`, `UNIQUE_KEY`(UNIQUE 인덱스의 열), `MULTIPLE_KEY`(UNIQUE가 아닌 인덱스의 첫 열).
- MySQL 8의 `JSON` 타입(245)이 아니라 MariaDB처럼 utf8mb4 `BLOB`(`LONGTEXT`)으로 보냅니다.
- 텍스트 행의 값은 `display.text()`의 MariaDB 텍스트(`DECIMAL(10,2)`의 `1.50`), 그 밖에는 SQLite 텍스트입니다. NULL은 `0xFB`. `BIT` 값은 MariaDB처럼 빅엔디언 바이트입니다(`b'0101'`은 `0x05`).
- 표현식의 타입은 문장이 매긴 타입이고(MariaDB의 `7 / 2`는 `NEWDECIMAL` 4자리, 비교는 `TINY`, `CAST(x AS CHAR)`는 `STRING`), 문장이 모르면 세션처럼 첫 행 값의 저장 클래스로 정합니다.

### 준비된 문장

준비된 문장은 `Session`의 프로토콜 중립 API([준비된 문장](#준비된-문장)) 위에 있습니다. `prepared.zig`에는 MySQL의 것(문장 id, 클라이언트가 묶은 매개변수 타입, `SEND_LONG_DATA`의 바이트, 이진 매개변수 읽기)만 있고, 실행·설명·트랜잭션 상태는 `Session.Prepared`가 합니다.

- `COM_STMT_PREPARE`: `Session.prepare()`. 문장은 하나만 받습니다: `MULTI_STATEMENTS`를 켠 클라이언트라도 두 번째 문장이 있으면 ERR 1064(MariaDB와 같음, `COM_QUERY`와 같은 판단), 빈 텍스트는 ERR 1065 `Query was empty`, 컴파일 오류는 그 ERR입니다. 답은 문장 id, 열 수, 매개변수 수, 매개변수 정의(타입은 `Prepared.parameterType()`, 모르면 `VAR_STRING`), 실행 전의 열 정의(`Prepared.columns`: 테이블 열은 선언 타입, 식은 문장이 매긴 타입, 모르면 `VAR_STRING`)입니다.
- `COM_STMT_EXECUTE`: NULL 비트맵, 새로 묶은 타입(없으면 앞 실행의 타입), 이진 값을 읽어 `Prepared.bind()`로 묶고 `Prepared.execute(0, sink)`로 모든 행을 보냅니다(커서 없음). 결과는 열 정의(실행 전의 것에서 모르는 식만 첫 행으로 정한 것)와 이진 행입니다. 묶을 수 없는 값(너무 큰 값)은 ERR 1210입니다. 문장 id `0xFFFFFFFF`는 MariaDB처럼 마지막으로 준비한 문장입니다. 커서 플래그는 무시하고(`SERVER_STATUS_CURSOR_EXISTS`를 보내지 않으므로 클라이언트는 행을 바로 읽음) 반복 횟수는 1입니다. 실행이 끝나면(실패해도) 문장을 `reset()`해 잠금을 놓습니다.
- 매개변수: `TINY`·`SHORT`·`YEAR`·`LONG`·`INT24`·`LONGLONG`(부호 없음 플래그, `i64`를 넘는 부호 없는 값은 십진 텍스트), `FLOAT`·`DOUBLE`, `DATE`·`DATETIME`·`TIMESTAMP`(`YYYY-MM-DD[ HH:MM:SS[.ffffff]]` 텍스트), `TIME`(`[-]HH:MM:SS[.ffffff]`, 일은 시간으로), BLOB 계열·`BIT`·`GEOMETRY`는 BLOB, 그 밖의 문자열·`DECIMAL`은 텍스트로 묶습니다. 저장할 때 방언의 값 변환이 열 타입으로 바꿉니다.
- `COM_STMT_SEND_LONG_DATA`: 매개변수의 바이트를 모아 다음 실행에 씁니다(BLOB 타입이면 BLOB, 아니면 텍스트). 답이 없습니다.
- `COM_STMT_RESET`은 모은 데이터를 버리고 OK, `COM_STMT_CLOSE`는 답이 없습니다. 없는 문장 id는 ERR 1243입니다.
- 이진 행의 값은 열 정의의 타입대로 씁니다. 다른 저장 클래스의 값은 그 타입으로 바꿉니다(정수 열의 실수는 반올림, 날짜로 읽을 수 없는 텍스트는 0 날짜). `NEWDECIMAL`, 문자열, `BIT`는 텍스트 행과 같은 바이트입니다.
- 스키마가 바뀌면(이 연결이든 다른 연결이든) 엔진이 문장을 다시 컴파일하고, `USE`는 준비된 문장을 만료시킵니다. 다시 컴파일된 문장은 실행할 때 열을 다시 설명합니다(`ALTER TABLE ... ADD COLUMN` 뒤의 `SELECT *`는 새 열까지 보냄). 준비 응답의 열 정의는 준비할 때의 것으로 남습니다(드라이버는 실행 응답의 것을 씁니다).

### 오류

- 오류 번호는 `Failure.number`(MariaDB 방언이 오류를 낸 곳에서 남긴 번호: 1146, 1062, 1064, 1048, 1452, 4025, 1690 ...)이고, 없으면 SQLSTATE에서 정합니다(`23505` → 1062, `42P01` → 1146, `57014` → 1317, `40001` → 1213, `55P03` → 1205 ...). 그것도 없으면 1105 `ER_UNKNOWN_ERROR`입니다.
- ERR의 SQLSTATE는 MariaDB가 그 번호에 쓰는 것입니다(모든 제약 위반은 `23000`, 없는 테이블은 `42S02`, 문법 오류는 `42000`, 그 밖은 `HY000`). `Failure.sqlstate`는 PostgreSQL 코드 공간이라 쓰지 않습니다.
- 메시지는 방언의 것이고, 취소된 문장만 MariaDB의 `Query execution was interrupted`로 바꿉니다.

### MariaDB 서버와 다른 점

| 항목 | xqlite |
| --- | --- |
| 인증 | `mysql_native_password`만 있습니다. 사용자는 하나(`user`)이고 권한이 없습니다. |
| 문자 집합 | utf8mb4만 있습니다. |
| 열 정의의 table | 별칭이 아니라 테이블 이름입니다. |
| 준비 응답의 열 타입 | 문장이 타입을 매기지 못한 표현식(MariaDB 방언에 규칙이 없는 식, 예: `id + 0.5`)은 실행 전에는 `VAR_STRING`이고, 실행 응답의 열 정의에서 첫 행으로 정합니다(드라이버는 실행 응답의 것을 씁니다). 매개변수도 문장이 타입을 모르면(rowid의 별칭인 정수 기본 키와 비교한 `?` 등, [준비된 문장](#준비된-문장)) `VAR_STRING`입니다. |
| `CREATE DATABASE`의 바뀐 행 수 | 0(MariaDB는 1). |
| `UPDATE`의 바뀐 행 수 | 조건에 맞은 행 수(`FOUND_ROWS`와 같음). |
| 결과에 없는 것 | 세션 추적(`SESSION_TRACK`)이 없으므로 클라이언트는 `USE` 뒤의 현재 데이터베이스를 직접 알지 못합니다(`mariadb` 클라이언트의 프롬프트). |
| 커서 | `COM_STMT_FETCH`가 없습니다. |
| `mariadb-dump` | 테이블 구조까지는 나오지만 `information_schema.COLUMNS`의 `GENERATION_EXPRESSION`이 없어 멈춥니다(방언의 `information_schema`). |

### MySQL 프로토콜의 테스트

- `src/server/mysql/test.zig`: 테스트 안의 작은 MySQL 클라이언트(핸드셰이크, `mysql_native_password`와 AuthSwitch, 결과를 한 줄씩 적음)로 루프백 서버를 확인합니다. 인증 성공·실패, 결과 집합의 타입·출처·플래그, 오류 번호와 SQLSTATE, 여러 문장과 `MORE_RESULTS_EXISTS`, 실패에서 멈춤, `IN_TRANS`, 경고 수, `MULTI_STATEMENTS`와 `DEPRECATE_EOF`가 없는 클라이언트와 `COM_SET_OPTION`, `COM_INIT_DB`와 핸드셰이크의 데이터베이스, `COM_PING`, `COM_STATISTICS`, `COM_FIELD_LIST`, `COM_RESET_CONNECTION`, 준비된 문장(이진 매개변수 `LONGLONG`·`DOUBLE`·문자열·`DATETIME`·`TIME`·BLOB·NULL, `SEND_LONG_DATA`, 실행 전에 타입을 아는 식, 이진 결과 행, 다시 실행, 스키마 변경 뒤 재컴파일과 `SELECT *`의 새 열, 문장 id -1, 닫기, 없는 id, 두 문장·빈 문장의 준비), `KILL QUERY`가 끝없는 재귀 CTE를 멈추는지와 `COM_PROCESS_KILL`이 연결을 닫는지, 열 수 없는 DB를 봅니다. MariaDB 방언이 없는 빌드에서는 SQLite 방언으로 도는 것만 봅니다.
- `src/cli/serve.zig`: 옵션 파서(`--pg`, `--mysql`, 둘 다 없음, 같은 포트)와, 두 프로토콜을 포트 0에 함께 띄워 PostgreSQL의 SSLRequest 답(`N`)과 MySQL의 핸드셰이크(프로토콜 10)를 받는 테스트.
- 실제 클라이언트: 호스트에서 `xqlite serve x.db --pg 15432 --mysql 33061 --host 0.0.0.0`을 띄우고 컨테이너의 `mariadb` 클라이언트로 붙습니다(macOS podman에서 `host.containers.internal`이 호스트입니다).

```sh
podman run --rm mariadb:11 mariadb -h host.containers.internal -P 33061 -u u --skip-ssl -t --column-type-info -e "SELECT ..."
podman run --rm mariadb:11 mariadb-admin -h host.containers.internal -P 33061 -u u --skip-ssl ping status
```

  기본 질의, 오류(1146, 1062, 1064, 1048, 1690), `--delimiter=//`로 한 `COM_QUERY`의 여러 문장, 트랜잭션, `SHOW WARNINGS`, `USE`와 `-D`, `--column-type-info`, `-vvv`의 `Query OK, 2 rows affected`, 다른 연결의 `KILL QUERY`/`KILL`, 비밀번호와 `--default-auth=client_ed25519`의 AuthSwitch를 확인했습니다. `mariadb` 클라이언트는 이진 프로토콜을 쓰지 않으므로 준비된 문장은 Zig 테스트로 봅니다.

## 다음 단계

1. **pgwire 다듬기**: 드라이버(pgjdbc, pgx)로 검증, TLS, `COPY`의 `WHERE`·`ON_ERROR ignore`·`DEFAULT`.
2. **방언의 타입 서술자**: 선언 타입 텍스트를 프로토콜 중립 타입으로 바꾸는 방언 훅. 각 방언의 타입 enum 위의 망라적 switch라서 `types.zig`의 이름 표가 필요 없어지고, `UNSIGNED`, `enum`, `year`, `xml`, 배열 같은 것도 다룹니다.
3. TDS.
4. MySQL 프로토콜의 나머지: `caching_sha2_password`(MySQL 8 클라이언트의 기본)와 SSL, 세션 추적(`USE`의 현재 데이터베이스, 시스템 변수), `COM_STMT_FETCH` 커서, `COM_CHANGE_USER`.
