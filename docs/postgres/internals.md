# PostgreSQL 호환: 내부 아키텍처 및 구현 세부사항

xqlite PostgreSQL 방언의 프론트엔드 파이프라인, 바이트코드/IR 변환 메커니즘, 스토리지 인코딩 및 엔진 확장 함수에 대한 기술 문서입니다.

---

## 1. 프론트엔드 모듈 아키텍처

PostgreSQL 방언 구현체는 `src/dialect/postgres/`에 위치하며, 독립적인 파서와 공용 IR 변환기를 통해 SQLite 코어로 컴파일됩니다.

```mermaid
flowchart TD
    SQL["PostgreSQL SQL 입력"] --> Lexer["tokenizer.zig (어휘 분석)"]
    Lexer --> Parser["parser.zig (재귀 하강 구문 분석)"]
    Parser --> Ast["AST / 구문 트리 IR (tree.zig)"]
    Ast --> Lower["ir/lower.zig (의미 분석 및 IR 내림)"]
    Lower --> Render["ir/render.zig (코어 바이트코드 및 VDBE 코드 생성)"]
    Render --> Core["xqlite 코어 엔진 (B-Tree, VDBE)"]
```

| 소스 파일 | 핵심 역할 |
| --- | --- |
| `frontend.zig` | 방언 진입점. 질의 문자열을 받아 어휘/구문 분석을 구동하고 IR 생성을 조율합니다. |
| `lexer.zig` | 공통 렉서(`sqllex.Lexer`)의 PostgreSQL 규칙(`$1` 매개변수, `$$` 달러 인용, `U&'..'`와 UESCAPE, 연산자 규칙)과 키워드 표, `E'..'`·`U&` 이스케이프를 푸는 `Decoder`. 문장을 미리 토큰화하며 렉서 오류를 냅니다(`statement()`). |
| `parser.zig` | SELECT, DML, DDL 전체를 아우르는 고성능 파서. 식과 연산자 우선순위를 PostgreSQL 규칙에 맞게 처리합니다. |
| `types.zig` | PostgreSQL 논리 타입 정의, 코어 스토리지 타입 매핑 및 OID 테이블 관리. |
| `overload.zig` | 연산자 및 함수 오버로딩 해결기. 인자 타입에 따른 최적 엔진 함수 매핑. |
| `pgcatalog.zig` | `pg_catalog` 및 `information_schema` 가상 테이블 구현. |
| `uuid.zig` | RFC 9562 UUID v4/v7 생성 및 16바이트 BLOB 직렬화 함수군. |
| `json.zig` | JSONB 바이너리 포맷 파싱 및 질의 최적화 루틴. |
| `arrays.zig` | 다차원 배열 텍스트 직렬화 및 슬라이스/원소 접근자 처리. |
| `ddl.zig`, `alter.zig` | DDL의 PostgreSQL 검사와 오류. `alter.zig`는 SQLite에 없는 ALTER TABLE: 여러 동작(동작마다 한 문장으로 차례로 실행, `catalog.codeExecDialect()`), `ALTER COLUMN`, `ADD`/`DROP CONSTRAINT`(`sqlite_schema`의 CREATE TABLE 텍스트를 `ir/coldef.zig`로 고치고 스키마를 다시 읽음, 행 검사는 그 앞, 새 타입의 값 쓰기는 그 뒤), 상수가 아닌 DEFAULT의 `ADD COLUMN`. |
| `alterkey.zig` | `ADD PRIMARY KEY`·`ADD UNIQUE`와 키의 `DROP CONSTRAINT`. 고유 인덱스를 만들어 `sqlite_schema`의 행을 `sqlite_autoindex_t_N`(텍스트 NULL)으로 바꾸고 CREATE TABLE 텍스트에 제약을 더합니다. 그래서 파일은 처음부터 제약과 함께 만든 것과 같고 SQLite도 읽습니다. 지울 때는 뒤의 자동 인덱스의 번호를 당기고, rowid인 키는 값을 열에 씁니다. |
| `depend.zig` | `DROP`(열, 테이블, 뷰, 시퀀스, 스키마, 열거형)과 키의 `DROP CONSTRAINT`에서 의존하는 것 찾기, 뷰·생성 열이 쓰는 열의 `ALTER COLUMN TYPE` 거절. 뷰가 읽는 테이블·열·시퀀스, 캐스트하거나 문자열과 비교하는 열거형, `GROUP BY`가 기대는 기본 키는 뷰의 질의를 해석해 얻고(`sql/view_uses.zig`), `CASCADE`와 열에 딸린 인덱스·키는 앞서 실행할 방언 문장으로 바꿉니다(`alter.steps()`). |
| `ddlcheck.zig` | SQLite는 받고 PostgreSQL은 거절하는 정의: 키의 열, CHECK·DEFAULT·생성 열·인덱스의 식, 외래 키의 대상과 타입, 뷰의 열. 식의 이름과 타입은 테이블 위의 질의로 따로 해석해 얻습니다(`ddltype.resolveApart()`). 모르는 타입은 통과시킵니다. |
| `names.zig` | 이름 없는 제약, 인덱스, 시퀀스의 이름(`makeObjectName()`, `ChooseConstraintName()`). CHECK의 이름은 CREATE TABLE 텍스트에, 다른 제약은 열로 만든 이름과 다를 때만 카탈로그(`constraint:...`)에 둡니다. |
| `longname.zig` | 63바이트를 넘는 식별자: 문장을 파싱하기 전에 긴 토큰의 값을 글자 경계에서 자르고 NOTICE `42622`를 남김. 파일에 긴 이름 그대로 있으면(v0.0.6까지) 자르지 않음. 카탈로그의 `name` 열과 비교하는 리터럴, `regclass`·`nextval()`의 이름은 알림 없이 자름. |
| `bytea.zig` | `bytea`와 만나는 타입 없는 문자열 리터럴(저장, 비교, `IN`, `CASE`, `coalesce()`, `||` ...)을 컴파일할 때 BLOB 상수로 바꿈. 그래서 열의 인덱스를 쓰고, 스키마에는 `X'..'`가 저장됨. 타입이 있는 텍스트와 섞으면 PostgreSQL의 오류. `text::bytea`는 문장에서 `xq_pg_bytea()`. |
| `indexkey.zig` | 고유 인덱스 위반의 DETAIL에 쓰는 키의 열과 식의 텍스트(`Constraint.key_columns`). |
| `ctas.zig` | `CREATE TABLE ... AS`, `SELECT ... INTO`: 질의의 열 이름과 타입(`dml.probe()`)으로 보통의 `CREATE TABLE`과 같은 STRICT 테이블을 만듭니다. `WITH NO DATA`인 자기 자신과 `INSERT INTO ... 질의`의 두 단계이고(`alter.steps()`, 모두 되거나 모두 안 됨), 문장의 매개변수는 단계에도 바인딩됩니다(`ConnState.steps_of`). |
| `params.zig` | 매개변수의 타입(`typing.Rules.params`): 비교하는 `varchar` 열은 `text`, `CASE`·`coalesce()`·`IN`·집합 연산의 공통 타입, 조건의 `boolean`, `LIMIT`의 `bigint`, 함수의 매개변수 타입. 와이어 서버의 `ParameterDescription`이 PostgreSQL과 같습니다. |
| `matview.zig` | 구체화된 뷰: `CREATE`(질의의 열 이름과 타입은 `dml.probe()`, `*`는 열로 풀어 씀, `WITH NO DATA`로 만들고 `REFRESH`하는 두 문장), `REFRESH`(`DELETE`와 `INSERT ... SELECT`를 한 프로그램으로), `ALTER`, `DROP`, 다른 문장의 쓰기와 채워지지 않은 뷰의 읽기를 거절. 파일의 모양은 `src/catalog/matview.zig`: 행은 보통 STRICT 테이블, 질의는 그 옆의 뷰 `xq_matview:이름`, 둘을 잇는 `xq_catalog`의 `matview` 항목. 질의가 뷰이므로 이름 바꾸기, 열거형 레이블 바꾸기, `VACUUM`, `ROLLBACK`, 의존성 찾기가 뷰와 같고, sqlite3는 확장 없이 행을 읽습니다. |
| `sequences.zig` | `ALTER SEQUENCE`(옵션, `RESTART`, `OWNED BY`)와 `ALTER VIEW`·`SCHEMA`·`SEQUENCE ... OWNER TO`. 소유는 `xq_catalog`의 열의 행(`key 'owns:시퀀스'`)입니다. |
| `enums.zig` | 열거형: `xq_catalog`의 행(`tbl ''`, `col` 타입 이름, `key 'enum'`, 값은 레이블의 JSON 배열), 열마다의 CHECK, 캐스트 `xq_pg_enum_in()`, 순서(collation `xq_pg_enum:타입:레이블,...`, 배열은 `xq_pg_enum_array:...`), `enum_range()` 등, `CREATE`/`ALTER`/`DROP TYPE`과 이름을 바꾼 레이블의 스키마 텍스트(`Rewriter`). |
| `enumcat.zig` | 카탈로그에서 본 열거형: `pg_type`·`pg_enum`의 행과 OID, 이름으로 찾기, 와이어 서버의 훅(`Hooks.user_types`). |
| `mathfuncs.zig` | 배정밀도의 삼각·쌍곡·특수 함수(`sind`, `erf`, `gamma` ...)와 그 오류, `round(x)`(짝수 쪽 반올림), PostgreSQL의 PRNG(xoroshiro128**, 세션의 `State.prng`)를 쓰는 `random()`·`random(min, max)`·`random_normal()`·`setseed()`. `exp`·`log`·`pow` 계열과 `erf`·`erfc`는 musl을 옮긴 `../libm.zig`. |
| `ordered.zig` | 분수 배열의 `percentile_cont(float8[])`·`percentile_disc(float8[])`(`xq_pg_percentile_*_arr`). 통계·순서 집합·가상 집합 집계 자체는 방언 밖의 `../stats.zig`(실수)와 `../decimal_sql.zig`(numeric의 분산)에 있고, 파서가 `WITHIN GROUP`을 집계의 `ORDER BY`로 내립니다. |
| `commands.zig` | `PREPARE`/`EXECUTE`/`DEALLOCATE`(세션의 문장 텍스트, `EXECUTE`는 인자를 넣어 `frontend.compile()`로 다시 컴파일하므로 문장의 명령(`Stmt.command()`)도 실행하는 문장의 것), `DISCARD`, `SET CONSTRAINTS`(이름을 찾고 `xq_pg_set_constraints()`를 부름), `LOCK TABLE`(`xq_pg_lock()`: 그 데이터베이스의 b-tree 트랜잭션을 `OP_Transaction`처럼 엶, `NOWAIT`는 바쁨 처리기를 부르지 않음). |
| `copy.zig` | `COPY`: 옵션의 검사, 나갈 행의 질의나 한 줄을 넣는 `INSERT`로 컴파일, `Parse.xq_copy`(`sql/copy.zig`). 데이터는 와이어 서버(`src/server/pg/copy.zig`)가 나릅니다. |
| `dtcompare.zig` | 날짜·시각의 비교: 날짜·시각과 만나는 리터럴과 매개변수를 상대의 타입으로 읽는 함수(`xq_pg_date()`, `xq_pg_timestamptz()` ...)로 감싸고, `date`와 `timestamp`를 비교하면 `date`를 `timestamp`로 바꿈. `overload.zig`가 비교·`IN`·`BETWEEN`에서 부름. |
| `timezone.zig` | 이름으로 시간대 찾기: 시스템의 TZif 파일, 없으면 바이너리의 표, 없으면 POSIX 문자열. 연결에 캐시(`State.zones`). |
| `dttz.zig` | 세션의 시간대를 쓰는 함수(`xq_pg_in_timestamptz()`, `xq_pg_tz_out()`, `xq_pg_tz_trunc()` ...). 모두 stable이라 인덱스와 생성 열에 쓸 수 없습니다. |
| `dtcast.zig` | 피연산자와 인자의 타입으로 그 함수를 고름: 리터럴과 매개변수의 읽기, `date`·`timestamp`에서 `timestamptz`로의 암묵 변환, 캐스트와 텍스트. `overload.zig`가 부릅니다. |
| `setconstraints.zig` | `SET CONSTRAINTS`의 외래 키별 모드(`State.constraints`, 세이브포인트별로 저장). `fkey.zig`가 `dialect.fkDeferred()`로 묻고, 모드가 바뀌거나 트랜잭션이 끝나면 문장을 만료시킴. `IMMEDIATE`와 실패한 `COMMIT`은 `PRAGMA foreign_key_check`로 미뤄 둔 위반을 찾음. `Hooks.commit_ends`면 `OP_AutoCommit`이 그 `COMMIT`에서 트랜잭션을 되돌려 끝냄. |
| `txn.zig` | 트랜잭션의 격리 수준·읽기 전용·`DEFERRABLE`(`State.tx`, `BEGIN`의 모드는 `Command.modes`로 `OP_AutoCommit`에), 그것을 바꾸는 규칙(`25001`), 읽기 전용 트랜잭션의 거절(`25006`: 문장이 시작할 때 `dialect.starting()`이 문장의 명령과 `OP_Transaction`이 쓰는 데이터베이스로 정함), 스냅숏을 지키는지(`keepsSnapshot()`, `src/sql/txnwait.zig`가 물음). |
| `cursor.zig` | 커서: `DECLARE`(실행할 때 질의를 돌려 행을 세션의 메모리에 둠, `xq_pg_cursor_declare()`), `FETCH`(커서의 열을 `json_each(xq_pg_cursor_fetch(...))`의 행 번호 위에서 `xq_pg_cursor_value()`로 읽는 질의, 열마다 질의가 준 타입: `tree.Func.result_type_id`), `MOVE`(`changes()`가 지나간 행 수), `CLOSE`, `WHERE CURRENT OF`(`rowid = xq_pg_cursor_rowid(...)`), `pg_cursors`(`xq_pg_cursors()`). 트랜잭션과 세이브포인트의 끝은 코어가 `dialect.transactionEnded()`·`savepointEnded()`로 알립니다. |
| `peers.zig` | 서버의 다른 세션과 나누는 것의 인터페이스(`Peers`: 와이어 서버의 `src/server/pg/Hub.zig`가 구현하고 `Db.setPeers()`로 답니다)와 연결의 상태(`State`: 쥔 잠금과 횟수, 커밋을 기다리는 알림과 `LISTEN`, 세이브포인트별). 커밋·롤백·세이브포인트는 코어의 `dialect.transactionEnded()`·`savepointEnded()`, 트랜잭션 블록 밖 문장의 끝은 `dialect.statementEnded()`로 압니다. |
| `advisory.zig` | `pg_advisory_*` 함수와 그 오류, `pg_locks`의 행(`xq_pg_locks()`). |
| `hash.zig` | `hashtext()`, `hashtextextended()`, `hashint4()`, `hashint8()`: PostgreSQL의 `hash_bytes()`(lookup3). 인덱스가 저장하므로 값이 바뀌지 않습니다. |
| `notify.zig` | `LISTEN`·`UNLISTEN`·`NOTIFY`(`xq_pg_listen()`, `xq_pg_unlisten()`, `xq_pg_notify()`를 부르는 문장), `pg_notify()`, 듣는 채널의 목록. |
| `inet.zig` | `inet`·`cidr`의 입력·출력 함수(`xq_pg_inet_in()`, `xq_pg_cidr_in()` ...), 연산자와 함수, 순서(collation `xq_pg_inet`). 주소의 파싱·출력·계산과 이진 형식은 `pkg/pgtext/src/net.zig`에 있고 와이어 서버도 씁니다. `xq_pg_inet()`·`xq_pg_cidr()`는 v0.0.6까지의 스키마가 부르던 입력입니다. |
| `macaddr.zig` | `macaddr`·`macaddr8`의 입력, 연산자, `trunc()`. 텍스트의 순서가 곧 값의 순서라 collation이 없습니다. |
| `netops.zig` | 식에서의 네트워크 주소: 상대가 주소인 리터럴·매개변수를 그 타입으로 읽는 함수로 감싸고, `cidr`를 `inet`으로 올리고, 순서 비교에 collation을 답니다. `overload.zig`가 비교·`IN`·`BETWEEN`·`CASE`·호출에서 부릅니다. |
| `dml.zig` | `MERGE`와 데이터 변경 `WITH`: 문장이 돌 때 실행할 단계(문장들)와, 단계가 남긴 행을 읽는 바깥 질의를 만듭니다([6장](#6-merge와-데이터-변경-with)). |
| `viewdml.zig` | 자동으로 갱신할 수 있는 뷰: 어느 뷰와 열에 쓸 수 있는지와 PostgreSQL의 오류, `WITH CHECK OPTION`과 뷰의 옵션([7장](#7-자동으로-갱신할-수-있는-뷰)). |
| `truncate.zig` | `TRUNCATE`: 참조하는 테이블의 검사와 `CASCADE`, 모든 테이블을 비우는 한 프로그램, 시퀀스 되돌리기. |
| `fromfunc.zig` | `FROM`에 쓴 값 하나짜리 함수: 행 하나의 서브쿼리 `(SELECT f(...) AS f) AS f`로 바꿉니다. |
| `plpgsql.zig`, `errcodes.zig` | `DO` 블록: 컴파일할 때 읽어(`Reader`) 문법과 지원하지 않는 문장을 가리고, 프로그램은 블록의 텍스트를 실행하는 명령 하나(`OP_SqlExec`, `rows.zig`의 `block`)입니다. 실행할 때 다시 읽어 해석하며(`Run`) 문장은 차례가 오면 컴파일합니다. 조건 이름과 SQLSTATE의 표가 `errcodes.zig`입니다. |
| `tempfunc.zig` | Sequelize `findOrCreate()`의 `pg_temp` 함수. 함수는 세션(`State.functions`)에 있고, 읽는 `SELECT`는 데이터 변경 `WITH`로 바뀌어 고유 위반의 DETAIL을 행의 값으로 냅니다. |
| `textformat.zig` | `format()`. 새 스키마는 `xq_postgres_format`을 부르고, 옛 스키마의 `format`은 SQLite의 것(`printf`)으로 남습니다. |
| `defaults.zig` | PostgreSQL이 보여 줄 DEFAULT의 텍스트를 만들어 `xq_catalog`의 `default` 키에 둡니다. 없으면(옛 테이블, 다른 식) `pgcatalog.defaultTexts()`가 스키마의 텍스트로 만듭니다. |
| `extension.zig` | `CREATE`·`DROP EXTENSION`. 설치한 것은 `xq_catalog`의 항목입니다. |
| `tablelike.zig` | `CREATE TABLE ... (LIKE ...)`: 원본의 열과 제약을 카탈로그의 텍스트로 풀어 쓴 문장을 컴파일합니다. |
| `indexopts.zig` | 인덱스의 방법, 연산자 클래스, `NULLS`, collation. B-Tree의 기본과 다르면 인덱스 텍스트의 주석(`/*xq_index:방법;항목...*/`)에 남고 카탈로그만 읽습니다. sqlite3와 다른 방언에는 보통 인덱스입니다. |
| `rename.zig` | 인덱스, 제약, 시퀀스, 뷰의 이름 바꾸기. |
| `maintenance.zig` | `VACUUM`, `ANALYZE`, `REINDEX`. SQLite의 모양(`VACUUM INTO`, `REINDEX t`)은 그대로 SQLite의 파서로 갑니다. |
| `rows.zig` | 단계의 실행(`Hooks.run_steps`, `OP_SqlExec`의 `0x0008`)과 단계가 남긴 행의 슬롯, 그것을 읽는 테이블 값 함수 `"xq_pg_rows_<hash>:<spec>"(slot)`. |

---

## 2. 스토리지 인코딩 및 직렬화 포맷

### 2.1 UUID 인코딩
- **저장 포맷**: 16바이트 바이너리 `BLOB` (네트워크 바이트 순서 / big-endian).
- **정렬 일관성**: RFC 9562 표준 바이트 순서와 SQLite의 `memcmp` 동작이 일치하므로 인덱스 정렬 시 추가 변환 비용이 없습니다.
- **UUIDv7 구조**:
  - 상위 48비트: Unix 타임스탬프 (밀리초)
  - 중간 12비트: 밀리초 내 단조 증가 시퀀스 카운터
  - 하위 68비트: 난수 엔트로피

### 2.2 JSONB 인코딩
- **바이너리 저장**: 공백이 제거되고 객체의 키가 사전순으로 정렬된 정규화된 표현으로 저장됩니다.
- **검색 최적화**: 경로 탐색 연산자(`#>`, `->`)는 전체 문서를 재파싱하지 않고 내부 토큰 오프셋을 직접 스킵하여 수행됩니다.

### 2.3 배열 (Arrays)
- **텍스트 정규화**: PostgreSQL의 표준 배열 출력 형식(예: `{1,2,3}`, `{"hello world","foo"}`)으로 정규화되어 `TEXT`로 저장됩니다.
- **다차원 배열**: `{{1,2},{3,4}}` 형태의 중첩 브레이스 구조를 유지하며, 인덱스 접근(`a[1][2]`) 시 필요한 부분만 파싱하여 읽어 들입니다.

### 2.4 timestamptz와 시간대

- `timestamptz`는 오프셋 없는 UTC 텍스트(`2024-01-02 03:04:05.5`)로 저장합니다. 시간대를 지원하기 전과 같은 형식이고, 세션의 시간대는 저장된 값과 인덱스의 순서를 바꾸지 않습니다. 세션의 시간대는 텍스트를 읽을 때와 보여 줄 때, 현지 시각으로 계산할 때만 씁니다.
- `infinity`와 `-infinity`는 그 텍스트 그대로입니다. 바이너리 순서에서 `-`는 숫자보다 앞이고 `i`는 뒤이므로 유한한 값의 인코딩을 바꾸지 않고 정렬됩니다.
- **스키마에 저장되는 함수의 뜻은 그대로입니다.** 세션의 시간대를 쓰는 계산은 새 이름의 stable 함수(`xq_pg_tz_*`, `xq_pg_in_*`)이고, 옛 함수(`xq_pg_timestamptz()`, `xq_postgres_date_trunc()` ...)는 전처럼 UTC로 계산합니다.
- 리터럴은 컴파일할 때 세션의 시간대로 읽어 UTC 상수로 바꿉니다(`z > '2024-01-02 09:00'`은 서울에서 `xq_pg_timestamptz('2024-01-02 00:00:00+00')`). 그래서 CHECK, 뷰, 부분 인덱스는 어느 세션에서도 같은 뜻이고 sqlite3 + 확장도 같게 읽습니다. `'now'`, `'today'`는 실행할 때 읽습니다.
- DEFAULT의 `now()`, `current_date`는 SQLite가 아는 텍스트로 저장하고 넣을 때 바꿉니다.
- **시간대 자료**: 시스템의 TZif 파일(`$TZDIR`, 없으면 `/usr/share/zoneinfo`)을 먼저 씁니다. 운영체제가 자료를 갱신하면 따라가기 위해서입니다. 이름은 글자, 숫자, `_`, `-`, `+`, `/`만 받고 `..`와 절대 경로는 열지 않습니다. 시스템에 없는 곳(WebAssembly, Windows, 작은 컨테이너)을 위해 599개 이름을 모두 압축한 표(tzdata 2026f, 29.5 KB, `pkg/datetime/src/tzdata.bin`)를 바이너리에 넣습니다. PostgreSQL 방언이 없는 빌드에는 들어가지 않습니다. 표는 `cd pkg/datetime && zig build tzdata -- /usr/share/zoneinfo`로 다시 만듭니다.

---

## 3. 타입 저장 변환 규칙 (`Rules.store`)

테이블 열에 값을 저장할 때 방언 규칙에 따라 타입 강제가 적용됩니다.

```mermaid
flowchart LR
    In["입력 값 (리터럴 또는 파라미터)"] --> Coerce["타입 강제 함수 (xq_pg_store_*)"]
    Coerce --> Check["CHECK 제약 검사"]
    Check --> Store["SQLite B-Tree 레코드 저장"]
```

1. **정수 열 (`smallint`, `int`, `bigint`)**:
   - 문자열 입력 시 공백을 허용하며 엄격한 범위 검사를 거칩니다. 부동소수점 숫자가 들어올 경우 0에서 먼 쪽으로 반올림(Round away from zero)하여 저장합니다.
2. **부동소수점 및 Numeric 열**:
   - 부동소수점 값은 IEEE 754 형식으로 변환되며, 비정상적 값(NaN, Infinity)은 PostgreSQL 에러 코드로 차단됩니다.
3. **불리언 열**:
   - `'t'`, `'true'`, `'1'`, `1`은 정수 `1`로, `'f'`, `'false'`, `'0'`, `0`은 정수 `0`으로 치환 저장됩니다.
4. **`inet`·`cidr` 열**:
   - 문자열과 매개변수는 `xq_pg_inet_in()`·`xq_pg_cidr_in()`를 거쳐 PostgreSQL의 출력 텍스트로 저장됩니다(`'2001:0db8::1'`은 `2001:db8::1`). 잘못된 값은 오류입니다. 같은 주소는 같은 텍스트이므로 `=`와 고유 인덱스는 텍스트 비교입니다. `cidr` 열에 `inet`을 넣으면 호스트 비트를 지웁니다(`xq_pg_inet_to_cidr()`).
   - `inet`의 텍스트는 길이가 최대면 길이를 쓰지 않고 `cidr`의 텍스트는 늘 쓰므로, 둘이 만나면 `cidr`를 `xq_pg_inet_in()`으로 감쌉니다. `cidr`와 상수만 만나는 `=`에서는 상수를 `cidr`의 꼴로 만들어(`xq_pg_cidr_key()`) 열의 인덱스를 씁니다.
   - 순서는 열거형과 같이 열이 아니라 비교와 정렬에 붙습니다: `<`·`>`·`BETWEEN`의 왼쪽, `ORDER BY` 항, `min`·`max`의 인자의 `COLLATE xq_pg_inet`, 그리고 `xq_pg_inet_greatest()`·`xq_pg_inet_least()`. 순서가 하나뿐이라 이름이 고정된 collation이고, 스키마의 텍스트에 남으므로 모든 방언이 찾습니다(`Hooks.shared_collations`). 배열끼리의 비교는 `xq_pg_array_inet`입니다. 기존 열과 인덱스는 BINARY 그대로 유효합니다.
5. **열거형 열**:
   - 레이블의 텍스트로 저장되고, 열의 CHECK(`invalid input value for enum T`)가 레이블 밖의 값을 막습니다. `ALTER TYPE ... ADD VALUE`/`RENAME VALUE`는 그 타입의 열이 있는 테이블마다 CHECK를 다시 씁니다.
   - 레이블의 순서는 열이나 인덱스가 아니라 비교와 정렬에 붙는 collation이 정합니다. `overload.zig`가 타입을 보고 `<`·`>`·`BETWEEN`의 왼쪽, `ORDER BY` 항, `min`·`max`의 인자에 `COLLATE "xq_pg_enum:mood:sad,ok,happy"`를 답니다. 이름이 순서를 다 말하므로 카탈로그 없이도 뜻이 같고, 뷰·CHECK·부분 인덱스의 텍스트에도 그대로 남습니다. 소문자, 숫자, `_`, `-`, ASCII 밖의 글자가 아닌 것은 `%xx`로 씁니다(collation 이름은 대소문자를 가리지 않으므로).
   - 열에 collation을 달지 않는 이유: 확장 없는 sqlite3에서도 테이블을 읽고 쓰고, 이전 버전이 만든 테이블도 고치지 않고 맞는 순서가 됩니다. 대신 범위 조건과 정렬은 인덱스를 쓰지 못합니다.
   - `ALTER TYPE`은 스키마 텍스트의 collation과 캐스트도 새 레이블로 바꿉니다. 남아 있는 레이블끼리의 순서는 그대로라 인덱스를 다시 만들 필요가 없지만, `RENAME VALUE`는 행보다 스키마를 먼저 바꾸므로 그 사이의 인덱스 조건이 어긋나지 않게 해당 테이블을 `REINDEX`합니다.
   - 배열은 텍스트 `{ok,sad}`로 저장하고, 열의 CHECK는 `xq_pg_enum_array(열, 레이블, 타입)`의 결과를 봅니다. 비교와 정렬에는 `COLLATE "xq_pg_enum_array:mood:sad,ok,happy"`가 붙습니다.
   - `RENAME VALUE`는 뷰·CHECK·인덱스 조건·`DEFAULT`의 문자열 가운데 그 타입인 것만 바꿉니다. 저장된 텍스트에는 상수의 타입이 없으므로 `deparse.zig`가 읽어 매긴 타입을 씁니다. 읽지 못하는 뷰에 같은 문자열이 있고 그 타입의 열을 가진 테이블을 읽으면, 어느 것이 레이블인지 알 수 없어 `0A000`으로 거부합니다. 바뀐 뷰는 저장해 둔 표시용 원문을 잃습니다.

문자열 상수의 `DEFAULT`는 테이블을 만들 때 열 타입의 캐스트로 계산해 상수로 둡니다(`parser.zig`의 `foldDefault()`: `bool DEFAULT 'f'`는 `DEFAULT (0)`). SQLite의 ADD COLUMN은 상수 DEFAULT만 받기 때문이기도 합니다.

---

## 4. OID 및 카탈로그 시스템 매핑

PostgreSQL 와이어 프로토콜 서버 및 드라이버 연동을 위해 내부 논리 타입과 표준 OID(Object Identifier)가 1:1로 매핑됩니다.

| 논리 타입 | OID | 배열 OID | 설명 |
| --- | --- | --- | --- |
| `bool` | 16 | 1000 | 불리언 |
| `bytea` | 17 | 1001 | 바이너리 데이터 |
| `name` | 19 | 1003 | 시스템 식별자 |
| `int8` | 20 | 1016 | 64비트 정수 |
| `int2` | 21 | 1005 | 16비트 정수 |
| `int4` | 23 | 1007 | 32비트 정수 |
| `text` | 25 | 1009 | 가변 길이 문자열 |
| `oid` | 26 | 1028 | 객체 식별자 |
| `json` | 114 | 199 | 텍스트 기반 JSON |
| `float4` | 700 | 1021 | 단정밀도 실수 |
| `float8` | 701 | 1022 | 배정밀도 실수 |
| `varchar` | 1043 | 1015 | 가변 길이 문자열 |
| `date` | 1082 | 1182 | 날짜 |
| `timestamp` | 1114 | 1115 | 타임스탬프 |
| `timestamptz` | 1184 | 1185 | 시간대 포함 타임스탬프 |
| `interval` | 1186 | 1187 | 시간 간격 |
| `numeric` | 1700 | 1231 | 임의 정밀도 숫자 |
| `uuid` | 2950 | 2951 | 128비트 UUID |
| `jsonb` | 3802 | 3807 | 바이너리 JSON |

열거형과 그 배열의 OID는 테이블처럼 이름에서 나옵니다(`pgcatalog.zig`의 `assign()`, 16384 이상). 그래서 연결을 바꾸거나 파일을 다시 열어도, `ADD VALUE`를 해도 같고, `pg_type.oid`, `pg_attribute.atttypid`, `'mood'::regtype`, 와이어 서버의 타입 OID가 모두 한 값입니다.

---

## 5. 엔진 전용 함수군 (`xq_pg_*`)

코어 SQLite VDBE에서 PostgreSQL 고유 연산 및 의미론을 수행하기 위해 방언 런타임 함수들이 등록됩니다.

- `xq_pg_any(val, arr, op)`: ANY / ALL 배열 원소 조건 검사.
- `xq_pg_array_valid(text)`: 배열 리터럴 구문 유효성 검사.
- `xq_pg_uuid(text)`: 텍스트를 16바이트 UUID BLOB으로 변환.
- `xq_pg_uuid_text(blob)`: 16바이트 UUID BLOB을 표준 36자 텍스트로 역변환.
- `xq_pg_interval_add(...)`: timestamptz와 interval 간의 복합 덧셈 연산(UTC).
- `xq_pg_in_timestamptz(text)`, `xq_pg_tz_out(z)`, `xq_pg_tz_date(z)`, `xq_pg_tz_pl_interval(z, iv)` ...: 세션의 시간대로 읽고, 보여 주고, 바꾸고, 더하는 함수(`dttz.zig`).

---

## 6. MERGE와 데이터 변경 WITH

SQLite에 없는 두 문장은 문장이 돌 때 차례로 실행하는 **단계**와, 단계가 남긴 행을 읽는 **바깥 질의**로 만듭니다(`dml.zig`).

- 단계는 `OP_SqlExec`(p1 `0x0008`) 하나에 담깁니다. 단계의 문장은 그때 연결의 방언으로 컴파일하고, 바깥 문장의 매개변수(`$1` ...)를 같은 번호로 받습니다(`rows.runSteps()`). 세이브포인트 없이 바깥 문장의 문장 트랜잭션 안에서 돌므로(바깥 문장은 대상 테이블의 데이터베이스에 쓰는 문장으로 컴파일됨), 어느 단계나 바깥 질의가 실패하면 문장 전체가 되돌아갑니다.
- 단계가 돌려준 행은 연결의 **슬롯**(`State.dml_rows`)에 남습니다. 슬롯 번호는 문장을 컴파일할 때 정하고, 문장이 다시 돌면 비우고, 바깥 질의 뒤에 풉니다. 바깥 질의는 그 행을 테이블 값 함수 `"xq_pg_rows_<hash>:<spec>"(slot)`로 읽습니다. 이름의 spec이 열의 이름과 타입(PostgreSQL 철자와 `Type`)이라 열은 원래 열·식의 타입이고(`Hooks.table_function_type`), 숨은 열 `xq_key`(조인의 몇 번째 행에서 왔는지), `xq_tag`(조인 행이 고른 `WHEN` 절, 바뀐 행의 동작), `xq_action`(`merge_action()`), `xq_target`(대상 행의 rowid)을 가집니다. rowid는 슬롯 안의 순서이고, `rowid = ?`는 그 행만 읽습니다.

`MERGE INTO t USING s ON cond WHEN ...`의 단계는 다음과 같습니다.

1. 조인: `SELECT t.rowid, CASE ... END, s.* FROM t {FULL|RIGHT|} JOIN (SELECT *, true AS xq_m FROM s) AS s ON cond`. `CASE`는 짝(일치, 원본만, 대상만)마다 조건이 맞는 첫 `WHEN` 절의 번호입니다. 원본의 열과 타입은 컴파일할 때 `SELECT * FROM s`를 따로 해석해 압니다.
2. 같은 대상 행을 바꾸는(`DO NOTHING`이 아닌) 조인 행이 둘이면 21000.
3. `WHEN` 절마다 그 절을 고른 조인 행에: `UPDATE t SET ... FROM rows AS s WHERE s.xq_tag = k AND t.rowid = s.xq_target`, `DELETE FROM t WHERE rowid IN (...)`, `INSERT INTO t (cols) SELECT values FROM rows AS s WHERE s.xq_tag = k ORDER BY s.rowid`(값의 `DEFAULT`는 그 열을 빼고, `DEFAULT VALUES`는 행마다 한 번). 바뀐 행 수가 문장의 `changes()`입니다.
4. `RETURNING`이 있으면 각 동작이 바꾼 행의 대상 열(그리고 `old.*`, `new.*`)을 남기고, 조인 순서로 정렬합니다. 바깥 질의는 `SELECT <RETURNING> FROM rows(대상) AS t LEFT JOIN rows(조인) AS s ON s.rowid = t.xq_key`입니다.

대상이 뷰이면 동작은 그 뷰에 대한 `UPDATE`/`DELETE`/`INSERT` 문장이고, [7장](#7-자동으로-갱신할-수-있는-뷰)의 길로 테이블에 씁니다. 조인은 대상 앞에 표시(`"xq_view_rows:"`)를 붙여, 뷰의 행에 테이블의 rowid를 `xq_rid`로 더한 것을 읽습니다. 동작의 문장도 대상의 행을 `t."xq_rid" = s.xq_target`으로 찾고, `UPDATE`가 남기는 rowid는 `old."xq_rid"`입니다(`INTEGER PRIMARY KEY`를 바꾸면 rowid가 바뀜).

`EXPLAIN`이면 단계를 실행하는 코드 대신, 이름(`Step.label`)이 있는 단계마다 그 줄과 단계 문장의 `EXPLAIN` 결과(컴파일할 때 따로 준비해 읽은 것, `rows.explainInto()`)를 `OP_Explain`으로 붙이고 바깥 질의의 계획을 뒤에 둡니다.

데이터 변경 `WITH`의 문장은 앞의 `WITH` 질의(데이터 변경 문장은 그 결과를 읽는 질의로)를 붙여 차례로 돌고, `RETURNING` 대신 대상의 모든 열과 `old.*`, `new.*`를 남깁니다. 그 CTE의 질의는 남긴 행 위의 `RETURNING` 목록입니다.

`RETURNING`의 `old.a`·`new.a`는 파서가 이름 `"\x00old"`·`"\x00new"`(SQL 텍스트에는 쓸 수 없는 이름)로 바꾸고, 코어의 `RETURNING` 해석(`resolve.zig`)이 그 이름을 바꾸기 전·뒤 행의 레지스터로 읽습니다(없는 쪽은 NULL). 단계가 남긴 행에서는 숨은 열 `"old.a"`·`"new.a"`입니다.

---

## 7. 자동으로 갱신할 수 있는 뷰

뷰에 대한 `INSERT`·`UPDATE`·`DELETE`는 단계 없이, 테이블에 쓰는 한 문장으로 바꿔 컴파일합니다. 그래서 바뀐 행 수, `RETURNING`의 Describe, `EXPLAIN`, `WITH`가 테이블의 것과 같은 길을 갑니다. 방언과 무관한 부분은 `sql/view_dml.zig`, PostgreSQL의 규칙과 오류는 `viewdml.zig`입니다.

- **뷰 읽기**(`view_dml.describe()`): 스키마가 가진 질의(SQLite 텍스트를 읽은, 해석하지 않은 `Select`)에서 쓸 수 없는 이유(`view_query_is_auto_updatable()`의 순서)와, 뷰의 열마다 읽는 테이블의 어느 열인지를 정합니다. 읽는 것이 뷰면 되풀이해 맨 아래 테이블(`View.root`)의 열까지 갑니다. `DISTINCT ON`처럼 풀어 쓴 질의로 저장된 뷰의 이유는 `pg_get_viewdef()`의 텍스트에서 찾습니다.
- **문장**: 파서가 읽은 문장 끝에서 `viewdml.zig`가 PostgreSQL의 검사를 하고, 쓰는 열의 이름을 테이블의 것으로 바꾸고, `tree.Through`를 붙입니다. `lower.zig`가 이것을 보고 다음으로 내립니다.
  - `UPDATE v SET a = e FROM f WHERE w` → `UPDATE t SET x = u.xq_v1 FROM (SELECT v.xq_rid, e AS xq_v1 FROM (뷰의 질의 + rowid) AS v, f WHERE w) AS u WHERE t.rowid = u.xq_rid`. 상수와 매개변수는 바로 대입해 열의 타입을 받습니다.
  - `DELETE FROM v USING f WHERE w` → `DELETE FROM t WHERE rowid IN (SELECT v.xq_rid FROM (뷰의 질의 + rowid) AS v, f WHERE w)`.
  - 플래너가 뷰의 질의를 펼치므로 `WHERE`는 테이블의 인덱스를 씁니다.
- **쓴 행 위의 식**(`RETURNING`, `ON CONFLICT DO UPDATE`, `CHECK OPTION`): 테이블의 열인 뷰의 열은 그 열이고, 나머지 식은 그 행을 뷰로 본 한 행짜리 서브쿼리(`rowOf()`: 뷰의 질의에서 `FROM`을 행의 값으로 바꾸고 `WHERE`를 뺀 것) 위의 스칼라 서브쿼리입니다. 뷰에 없는 테이블의 열이 이름으로 잡히지 않도록 먼저 뷰의 열만으로 해석해 봅니다.
- **`WITH CHECK OPTION`**: 옵션은 카탈로그의 뷰 항목 `pg.reloptions`에 `pg_class.reloptions`의 텍스트로 두고, 뷰의 텍스트는 그대로입니다(sqlite3가 읽음). 검사할 뷰의 `WHERE`들(안쪽 뷰부터)은 `RETURNING`의 자리(`Returning.xq_checks`)에서, 그 행의 제약을 모두 통과한 뒤에 계산합니다.
