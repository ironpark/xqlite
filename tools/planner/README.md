# 쿼리 플래너 차등 테스트

같은 데이터베이스에서 같은 SQL을 실행해 세 가지를 비교합니다.

- `res`: 쿼리 결과를 sqlite3 3.54.1과 비교합니다. DML이면 실행 뒤 `.dump`와 `PRAGMA integrity_check` 결과까지 비교합니다.
- `eqp`: `EXPLAIN QUERY PLAN` 트리를 xqlite의 기록과 비교합니다.
- `code`: `EXPLAIN` 바이트코드(addr, opcode, p1~p5)를 xqlite의 기록과 비교합니다. 트리거 서브프로그램은 xqlite의 EXPLAIN이 아직 나열하지 않으므로 메인 프로그램만 봅니다.

실행 계획과 바이트코드는 SQLite와 같지 않아도 됩니다([AGENTS.md](../../AGENTS.md#지켜야-할-것)). 대신 달라진 것은 누군가 의도하고 확인한 것이어야 하므로 기록과 비교합니다. 기록을 만든 시점(v0.0.4)에는 모든 케이스의 실행 계획과 바이트코드가 sqlite3와 같았습니다.

## 기록

`tools/planner/expected/NAME.plan`이 `NAME.txt`의 기록입니다. 쿼리마다 한 줄에 `EXPLAIN`의 SHA-256(16진수 16자리), `EXPLAIN QUERY PLAN`의 SHA-256, 쿼리가 있고, `----` 줄이 블록을 나눕니다. 텍스트 전체가 아니라 해시를 두는 것은 크기 때문입니다.

- 기록과 다르면 `FAIL[code]`나 `FAIL[eqp]`입니다. 케이스 파일의 쿼리가 기록과 다르면 `STALE RECORDING`, 기록이 없으면 `NOT RECORDED`로 실패합니다.
- 해시로는 무엇이 달라졌는지 볼 수 없습니다. 바꾸기 전의 xqlite를 따로 빌드해 두고 `--base`로 비교하면 달라진 쿼리와 diff가 나옵니다.

  ```sh
  git stash && zig build -p /tmp/xq-base && git stash pop      # 바꾸기 전 빌드
  zig build tools
  zig-out/bin/xqt planner --base /tmp/xq-base/bin/xqlite -k code,eqp -v
  zig-out/bin/xqt planner --record                             # 확인한 뒤 기록 갱신
  ```

- `--vs-sqlite`는 예전처럼 실행 계획과 바이트코드를 sqlite3와 비교합니다. SQLite와 얼마나 달라졌는지 볼 때 씁니다.
- 기준 셸이 셋업을 `.testctrl prng_seed 1`로 돌리므로 `random()`·`randomblob()`을 쓰는 셋업도 실행마다 같은 데이터베이스를 만듭니다. 실행 디렉터리의 경로는 `DIR`로 바꿔서 해시합니다.

다른 테스트 도구는 [테스트와 검증](../../docs/testing.md)에 정리되어 있습니다.

## 기준 셸

`sqlite3` 셸의 기본 빌드는 `SQLITE_ENABLE_EXPLAIN_COMMENTS`를 켜는데, 이 옵션은 주석용 `OP_Noop`을 끼워 넣습니다. 바이트코드를 비교하려면 이 옵션을 뺀 3.54.1 셸이 필요합니다. `zig build tools`가 `build.zig.zon`에 고정한 SQLite 아말감으로 그런 셸을 `zig-out/bin/sqlite3-planner`에 빌드하고, `xqt planner`는 `SQ`가 없으면 그것을 씁니다([테스트와 검증](../../docs/testing.md#기준-sqlite3-셸)).

## 사용법

```sh
zig build tools
zig-out/bin/xqt planner tools/planner/planner.txt -v
zig-out/bin/xqt planner -k code tools/planner/window.txt
zig-out/bin/xqt planner     # vtablog.txt를 뺀 전부
zig-out/bin/xqt planner gen hard 1 8 15 > /tmp/c1.txt && zig-out/bin/xqt planner /tmp/c1.txt
```

- `xqt planner`는 파일마다 실패한 쿼리를 `FAIL[종류] block N: 쿼리`로, 마지막에 `N queries; failures: code=…, eqp=…, res=…`를 출력합니다. `-k res,eqp,code`로 비교할 것을 고르고, `-v`는 다른 부분을 보여 줍니다(`--base`·`--vs-sqlite`의 바이트코드는 unified diff, 기록과 비교할 때는 지금의 출력). 블록의 셋업을 모두 병렬로 만든 뒤, 쿼리를 블록 안에서도 8개씩 나눠 각자 블록 디렉터리의 사본에서 병렬로 돌립니다. 엔진은 쿼리마다 60초가 지나면 `TIMEOUT`이 됩니다.
- `--known FILE`은 알려진 차이의 목록(`known-failures.list`, 줄마다 `케이스파일 종류 쿼리`)입니다. 항목 하나는 실패 하나와 정확히 맞아야 합니다. 목록에 있는 실패는 `KNOWN`으로 출력하고 종료 코드에 넣지 않으며, 다시 같아진 항목은 `FIXED`로 실패하고, 목록에 없는 실패는 모두 실패입니다. `zig build check`가 이 목록을 씁니다.
- 케이스 파일은 `----` 줄로 블록을 나눕니다. 블록마다 `==` 줄 앞은 스키마와 데이터(기준 셸로 한 번 만들어 둠), 뒤는 한 줄에 쿼리 하나입니다.
- `vtab.txt`는 가상 테이블 케이스입니다. 두 엔진에 다 있는 모듈만 씁니다: `pragma_*` 테이블 값 함수(`sqlite_schema`와 조인, 숨은 열 제약, ORDER BY, LIMIT), 셸이 등록하는 `generate_series`, `bytecode()`/`tables_used()`, `sqlite_schema`에 써 넣은 가상 테이블(xConnect, DDL)과 오류("no such module", "may not be modified" 등). 일부는 SQLite TCL 테스트(`tabfunc01.test`, `pragma5.test` 등)에서 뽑았습니다.
- `vtablog.txt`는 `ext/misc/vtablog.c`(모듈 메서드 호출을 모두 출력하는 가상 테이블)로 xBestIndex 입력, xUpdate 인자, 트랜잭션·세이브포인트 호출 순서를 비교합니다. vtablog.c를 넣어 빌드한 sqlite3가 필요하고, xqlite는 `XQ_VTABLOG=1`일 때 셸에 Zig 포팅(`src/ext/vtablog.zig`)을 등록합니다. 아말감(`make sqlite3.c shell.c`)으로 다음처럼 빌드합니다.

  ```sh
  cat > extra.c <<'C'
  #include "sqlite3.h"
  int sqlite3_vtablog_init(sqlite3*, char**, const void*);
  int vtablog_extra_init(const char *z){
    (void)z;
    return sqlite3_auto_extension((void(*)(void))sqlite3_vtablog_init);
  }
  C
  clang -O1 -DSQLITE_DQS=0 -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_ENABLE_STMTVTAB \
    -DSQLITE_ENABLE_BYTECODE_VTAB -DSQLITE_STRICT_SUBTYPE=1 \
    -DSQLITE_EXTRA_INIT=vtablog_extra_init -DSQLITE_CORE \
    -o /tmp/sqref-vtablog/sqlite3 shell.c sqlite3.c ref/sqlite/ext/misc/vtablog.c extra.c -lpthread -lm
  XQ_VTABLOG=1 SQ=/tmp/sqref-vtablog/sqlite3 zig-out/bin/xqt planner tools/planner/vtablog.txt
  ```

  블록마다 가상 테이블을 하나만 둡니다. 스키마 해시를 도는 순서(연결을 닫을 때의 xDisconnect, integrity_check의 xIntegrity)가 SQLite의 해시와 다르기 때문입니다.
- 셋업 줄 중 `.`으로 시작하는 줄은 dot-command로 따로 넘깁니다(예: `.dbconfig defensive off`). `.each SQL` 줄은 블록의 모든 쿼리 앞에 같은 연결에서 `SQL`을 실행합니다(예: `.each ATTACH 'aux.db' AS aux`). 두 엔진은 블록마다 따로 둔 디렉터리에서 실행하므로 SQL의 상대 경로 파일은 그 안에 생깁니다. 쓰기가 있는 쿼리(SELECT/VALUES가 아니거나 `;`이 있는 쿼리)는 세 비교 모두 DB 사본에서 돌립니다. EXPLAIN도 첫 문장 뒤의 문장은 실제로 실행되기 때문입니다.
- EXPLAIN의 P4에 나오는 `vtab:주소`는 `vtab:PTR`로 바꿔서 비교합니다.
- `json.txt`는 JSON 함수 케이스입니다. SQLite TCL 테스트(`json1*.test`, `json50*.test`, `jsonb01.test`)에서 뽑은 쿼리와, 끝부분의 `json_each`/`json_tree` 블록(같은 테스트와 `join.test`, `join8.test`, `whereF.test`, `tabfunc01.test` 등에서 뽑은 쿼리, 조인·상관 인자·경로 인자·ORDER BY/LIMIT·JSONB 입력·오류를 다루는 쿼리)으로 이루어집니다.
- `attach.txt`는 `ATTACH`/`DETACH` 문장 자체(`sqlite_attach()`/`sqlite_detach()`를 부르는 `OP_Function`, `OP_Expire`)와 붙인 데이터베이스 위의 조인, DML, 트리거, 뷰, PRAGMA, `sqlite_schema` 케이스입니다. 스키마를 해시 순서로 도는 `integrity_check`와 `table_list`는 뺐습니다. 해시 순서가 SQLite와 다르기 때문입니다.
- `analyze.txt`는 `ANALYZE`와 `PRAGMA optimize` 케이스입니다. 모든 형태의 `ANALYZE`(데이터베이스, 테이블, 인덱스, TEMP, 오류)의 바이트코드와 `sqlite_stat1` 행, `analysis_limit`, sqlite3가 분석한 DB와 같은 연결에서 분석한 DB의 통계에 따라 달라지는 실행 계획, 직접 쓴 `unordered`·`sz=`·`noskipscan` 표시, 스키마 해시 순서가 드러나는 테이블 30여 개짜리 DB를 비교합니다.
- `vacuum.txt`는 `VACUUM`과 `VACUUM INTO`의 모든 형태(스키마 이름, INTO 식, TEMP, 오류)의 `OP_Vacuum` 바이트코드와, `page_size`·`auto_vacuum`을 바꾼 VACUUM 뒤의 `.dump`·`integrity_check`·PRAGMA 결과(롤백 저널, WAL, 붙인 DB)를 비교합니다. VACUUM이 행을 옮기는 전송 최적화(`INSERT INTO t1 SELECT * FROM t2`)가 쓰이는 경우와 쓰이지 않는 경우의 바이트코드도 비교합니다.
- `wal.txt`는 WAL PRAGMA(`journal_mode` 전환, 모드별 `wal_checkpoint`, `wal_autocheckpoint`) 케이스입니다. 롤백 저널 DB와 WAL DB에서 결과와 `OP_JournalMode`·`OP_Checkpoint` 바이트코드를 비교합니다.
- `pager.txt`는 페이저 PRAGMA 케이스입니다. `journal_mode=MEMORY`의 트랜잭션·세이브포인트, `locking_mode`(스키마 있는·없는 형태, TEMP, WAL과 함께), `mmap_size`(설정, 맵을 거친 읽기·쓰기·WAL, 파일이 없는 데이터베이스의 빈 결과)를, 붙인 `:memory:`와 `''` 데이터베이스의 저널·잠금 모드, 트랜잭션과 함께 비교합니다.
- `utf16.txt`는 UTF-16 데이터베이스 케이스입니다. 셋업의 첫 줄이 `PRAGMA encoding = 'UTF-16le'`(또는 `be`)라 기준 셸이 UTF-16 파일을 만들고 xqlite가 그것을 읽고 씁니다. 저장된 바이트로 정해지는 인덱스·`ORDER BY` 순서, NOCASE·RTRIM의 변환 비교, `hex()`·`octet_length()`·CAST, LIKE 최적화, 함수와 JSON, DML·ALTER·VACUUM·REINDEX, P4에 UTF-16 값이 들어가는 ADD COLUMN 기본값을 비교합니다.
- `math.txt`는 `SQLITE_ENABLE_MATH_FUNCTIONS`의 수학 함수 케이스입니다. 정수, 실수, 텍스트, BLOB, NULL 인자의 결과와 타입(정의역 밖은 NULL), 인자 수 오류, `pragma_function_list`, 상수 인자의 상수 접기, 식 인덱스·생성 열·CHECK·뷰·WHERE 안의 호출을 비교합니다. 삼각·쌍곡 함수와 `log10`·`log2`의 마지막 비트는 libm마다 달라(xqlite는 musl의 것, 기준 셸은 플랫폼의 것) `printf('%.12g', ...)`로 비교합니다.
- `range.txt`는 인덱스 범위 스캔(`where_code.zig`의 `codeIndexLoop()`) 케이스입니다. 시작·끝 경계의 조합(없음, `>`, `>=`, `<`, `<=`, `BETWEEN`, 등호 접두만), DESC 열과 역방향 스캔에서 시작과 끝이 바뀌는 경우, `IS NULL`·`IS NOT NULL`, `NULLS FIRST/LAST`의 두 번 스캔(big-null, LEFT JOIN 안에서도), row value 범위, LIKE·GLOB 범위, 스킵 스캔, `IN`의 seek-scan과 early-out, Bloom 필터, 덮는 인덱스와 테이블 탐색(WITHOUT ROWID, 다중 OR, RIGHT JOIN의 짝 없는 행), 부분·식 인덱스, 조인 안쪽 루프의 범위, `min()`/`max()`로 그 함수의 모든 갈래를 지납니다.
- `window.txt`는 윈도우 함수 케이스입니다. SQLite TCL 테스트(`window*.test`)에서 뽑은 쿼리와, 뷰·서브쿼리·조인·복합 SELECT·DML 등 select.c와 맞물리는 경로를 다루는 쿼리로 이루어집니다.
- `xqt planner gen basic|hard SEED NBLOCKS NQUERIES`는 시드로 무작위 케이스를 만들어 표준 출력에 씁니다. 같은 인자면 바이트까지 같은 케이스가 나오고, 예전 Python 생성기로 만든 케이스와도 같습니다(CPython의 `random.Random`을 그대로 옮김). `hard`는 ANALYZE 통계, 스킵 스캔, collation, 식·부분 인덱스, row value, 상관 서브쿼리, 중첩 조인, 트리거, 외래키를 다룹니다.
- `SQOPT=MASK`를 주면 기준 셸에서 `.testctrl optimizations MASK`로 해당 최적화를 끕니다. xqlite에 아직 없는 최적화를 빼고 비교할 때 씁니다.
- Debug 빌드에서는 `XQ_WHERETRACE=1`로 플래너가 만든 WhereLoop 목록을 SQLite 디버그 빌드의 `.wheretrace`와 같은 형식으로 출력합니다. 비용 계산이 어긋날 때 `-DSQLITE_DEBUG -DSQLITE_ENABLE_WHERETRACE`로 빌드한 sqlite3의 출력과 줄 단위로 비교하면 됩니다.
