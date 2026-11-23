# SQLite 호환: 차이와 제한

xqlite의 SQLite 방언이 SQLite 3.54.1과 다른 점입니다. 기준은 옵션 없이 빌드한 SQLite이고, 비교에는 `zig build tools`가 만드는 `zig-out/bin/sqlite3-planner`(3.54.1, `SQLITE_ENABLE_MATH_FUNCTIONS` 등 몇 가지만 켬)를 씁니다.

## 같은 것

- 파일 형식, 저널·WAL 형식. sqlite3가 만든 핫 저널과 WAL을 복구합니다.
- 텍스트 인코딩. UTF-16le/be 데이터베이스(`PRAGMA encoding`, `sqlite3_open16()`)를 SQLite처럼 만들고, sqlite3가 만든 UTF-16 파일을 읽고 씁니다. 인덱스 순서, `hex()` 결과, collation의 변환까지 같습니다([features.md](features.md#1-스토리지-및-저널링-기능)).
- 결과와 오류 문구. sqllogictest 전체(스크립트 622개, 테스트 5,939,879개)와 SQLite의 퍼즈 코퍼스(fuzzcheck)를 통과합니다.
- C ABI: `sqlite3.h`의 함수 308개 중 297개([c-api.md](../c-api.md)). 스냅숏, `vfs_register`, 권한 검사기, 직렬화도 있습니다.

## 다른 것

| 항목 | SQLite | xqlite |
| --- | --- | --- |
| 수학 함수(`sin`, `exp`, `pow` ...)의 마지막 비트 | 플랫폼 C 라이브러리의 libm | 어느 플랫폼, 빌드 모드, WebAssembly에서나 musl의 libm(`src/dialect/libm.zig`). musl과 같고(`log2`는 musl 1.2의 Arm 코드가 아닌 FreeBSD의 것), `exp`·`ln`·`pow`는 같은 Arm 코드를 쓰는 glibc와도 대개 같음. macOS의 sqlite3와는 `exp`·`ln`·`pow`의 0.1% 안팎, 삼각·쌍곡 함수의 수 %(`tan`은 36%)가 1~3 ULP 다름 |
| `PRAGMA compile_options` | 빌드의 옵션 | `ATOMIC_INTRINSICS=1`, `COMPILER=zig-...`, `SYSTEM_MALLOC`, `THREADSAFE=1`. 수학 함수가 있어도 `ENABLE_MATH_FUNCTIONS`는 나오지 않음(목록은 기본 빌드의 것, [c-api.md](../c-api.md)) |
| `EXPLAIN`의 트리거 서브프로그램 | 메인 프로그램 뒤에 나열 | 메인 프로그램만 |
| Windows | win32 VFS | 없음(POSIX, WASI, 메모리 VFS) |

공유 캐시(`cache=shared`, `sqlite3_enable_shared_cache()`)는 SQLite와 같이 동작합니다: 연결들이 페이지 캐시와 스키마를 함께 쓰고 테이블 잠금(`OP_TableLock`)으로 서로를 막습니다([c-api.md](../c-api.md#공유-캐시)). SQLite도 권하지 않는 기능입니다.

`journal_mode=MEMORY`, `locking_mode=EXCLUSIVE`(WAL이면 힙 메모리의 wal-index), 파일 없는 `:memory:` 데이터베이스, `mmap_size`의 메모리 맵 읽기는 SQLite와 같습니다([지원 기능](features.md#1-스토리지-및-저널링-기능)).

SQLite가 아닌 방언(PostgreSQL, MariaDB, MSSQL, Oracle)은 UTF-8 데이터베이스에서만 씁니다. 방언 함수, 카탈로그, 값 표시가 텍스트를 UTF-8로 읽기 때문입니다. UTF-16 데이터베이스에서 그 방언으로 문장을 준비하면 `the postgres dialect does not support UTF-16 databases` 같은 오류입니다. 인코딩은 스키마를 읽어야 알 수 있으므로 문장을 컴파일하기 전과 후에 검사합니다. 방언과 상관없이 SQLite 문법으로 넘기는 명령(`PRAGMA`, `ATTACH`, `DETACH`, `VACUUM`, `REINDEX`)은 돌므로 `PRAGMA xq_dialect = 'sqlite'`로 돌아갈 수 있습니다.

수학 함수는 SQLite 방언에만 있습니다. 다른 방언의 연결은 같은 이름의 자기 함수를 부르거나(PostgreSQL의 `sin`), 전처럼 없는 함수로 다룹니다(PostgreSQL의 `log2`). 그래서 SQLite 방언에서 만든 CHECK, 생성 열, 식 인덱스, 뷰가 수학 함수를 부르면 다른 방언의 연결에서는 그 식을 계산하지 못하거나(`unknown function: log2()`) 그 방언의 함수로 계산합니다. 방언이 가린 다른 내장 함수에도 있는 제한입니다.

## 없는 확장

옵션 없는 SQLite 빌드에도 없는 것들입니다. 배포판의 sqlite3(예: macOS의 `/usr/bin/sqlite3`)는 대개 켜고 빌드하므로, 그런 셸과 비교하면 차이입니다.

- 전문 검색 FTS3/4/5, R*Tree, Geopoly, session, `dbstat`, `sqlite_dbpage`
- `median()`/`percentile()`(`SQLITE_ENABLE_PERCENTILE`), `SQLITE_ENABLE_UPDATE_DELETE_LIMIT`의 `DELETE ... ORDER BY ... LIMIT`
- preupdate 훅(`SQLITE_ENABLE_PREUPDATE_HOOK`, [c-api.md](../c-api.md#preupdate-훅))

다른 확장은 `sqlite3_load_extension()`으로 올릴 수 있습니다([load-extension.md](../load-extension.md)).

## 내부 구현의 차이

결과는 같고 실행 방식이 다릅니다. 바이트코드(`EXPLAIN`)와 실행 계획(`EXPLAIN QUERY PLAN`)은 v0.0.4까지 `tools/planner`의 모든 케이스에서 sqlite3와 같았지만, 앞으로는 맞추지 않습니다. `EXPLAIN`의 내용, `bytecode()` 가상 테이블, `sqlite3_stmt_status()`의 카운터가 SQLite와 달라질 수 있습니다.

- 메모리 맵(`PRAGMA mmap_size`)에서 페이지를 바로 읽는 것은 읽기 트랜잭션 안에서만입니다. SQLite는 쓰기 트랜잭션 안의 읽기 커서도 맵의 페이지를 받는데(`PAGER_GET_READONLY`), xqlite의 B-tree는 이 표시를 넘기지 않아 그때는 페이지 캐시로 읽습니다. 맵을 키우는 것은 SQLite처럼 기존 매핑 뒤에 이어 붙이거나(Linux는 `mremap()`) 안 되면 새로 매핑합니다.
- 메모리 저널(`memjournal.zig`)은 청크 목록을 SQLite처럼 두지만, 문장 저널(서브 저널)은 예전처럼 늘 메모리 버퍼입니다(`SQLITE_STMTJRNL_SPILL=-1`과 같음).
- 정렬기는 레코드마다 첫 정렬 열의 64비트 정규화 키를 함께 두고 먼저 비교합니다([internals.md](internals.md)).
- 정렬기는 PMA(임시 파일에 쓴 정렬된 묶음)가 몇 개든 병합 엔진 하나로 한 번에 합칩니다. SQLite는 PMA가 16개(`SORTER_MAX_MERGE_COUNT`)를 넘으면 16개씩 묶은 병합 트리를 만들고 각 하위 트리의 출력을 두 번째 임시 파일에 썼다가 다시 읽는데(`IncrMerger`, 작업 스레드를 위한 구조), 스레드 없이도 모든 PMA의 읽기 버퍼를 한꺼번에 열므로 메모리는 줄지 않고 단계마다 모든 레코드를 한 번 더 쓰고 읽습니다. 같은 키의 레코드는 어느 쪽이든 PMA 순서, 그 안의 순서로 나오므로(넣은 순서) 결과는 같습니다.
- `ORDER BY` 없는 재귀 CTE의 큐는 임시 테이블이 아니라 FIFO 커서입니다(`src/vdbe/queue.zig`). SQLite에 없는 opcode `OP_OpenQueue`(P1 커서를 빈 큐로 엶, 열려 있으면 비움), `OP_QueuePush`(P2 레지스터의 레코드를 P1 큐 끝에 넣음), `OP_QueuePop`(P1 큐 맨 앞의 레코드를 의사 커서 P3의 레지스터로 옮김, 비었으면 P2로 점프)을 씁니다. SQLite의 `OP_Rewind`·`OP_NullRow`·`OP_RowData`·`OP_Delete`(꺼내기)와 `OP_NewRowid`·`OP_Insert`(넣기)가 각각 명령 하나가 되므로 이런 질의의 `EXPLAIN`은 SQLite와 다릅니다. 행이 나오는 순서는 같습니다(넣은 순서, SQLite에서는 rowid 순서). `UNION`이면 중복을 거르는 임시 인덱스는 그대로 두고, `ORDER BY`가 있으면(우선순위 큐) SQLite처럼 임시 인덱스를 씁니다.
  - 큐는 32KiB 청크에 레코드를 이어 두고, 다 읽은 청크는 할당자에 돌려줍니다(하나는 다음 청크로 남겨 둠). 메모리에 든 청크가 정렬기가 PMA를 쓰는 크기(`cache_size`에서, 최소 250페이지)를 넘으면 그다음 청크부터 임시 파일에 이어 쓰고 차례가 오면 하나씩 다시 읽습니다. SQLite의 임시 테이블이 페이지 캐시를 넘으면 임시 파일로 넘기는 것처럼 너비 우선 탐색의 큰 프런티어에도 메모리가 묶입니다. `temp_store=MEMORY`이면 SQLite처럼 모두 메모리에 둡니다.
- 한 opcode가 플래그에 따라 두 가지 일을 하던 것은 opcode를 나눴습니다. EXPLAIN의 해당 줄만 다르고 결과는 같습니다.
  - `OP_OpenWriteReg`: 방금 만든 B-tree를 쓰기로 엽니다. 루트 페이지가 P2 레지스터에 있습니다(SQLite에서는 `OPFLAG_P2ISREG`(P5의 0x10)를 단 `OP_OpenWrite`). `CREATE TABLE ... AS`, `CREATE INDEX`, `sqlite_stat1`을 새로 만드는 `ANALYZE`가 냅니다. 스키마의 테이블을 여는 것이 아니므로 `tables_used()`에는 SQLite처럼 나오지 않습니다.
  - `OP_IsTypeReg`: P3 레지스터 값의 타입이 P5의 타입 중 하나이면 P2로 점프합니다(SQLite에서는 P1이 -1인 `OP_IsType`). `OP_IsType`은 늘 P1 커서의 P3번 열을 봅니다. `PRAGMA integrity_check`가 VIRTUAL 생성 열과 친화성 변환 뒤의 값에 씁니다.
  - `OP_Clear`: 변경 수를 세는지는 P5(1이면 셈)이고, P3은 지운 행 수를 더할 레지스터이거나 0입니다(SQLite에서는 P3가 -1이면 세기만, 양수이면 그 레지스터에도 더함).
- 실행에 쓰이지 않던 피연산자를 SQLite와 같게 하려고 채우던 것은 뺐습니다. `RIGHT JOIN`의 Bloom 필터에 넣는 `OP_FilterAdd`의 P5(SQLite에서는 바로 앞 `OP_IdxInsert`에 줄 `OPFLAG_USESEEKRESULT`가 여기 붙음), `x IN (x, ...)`처럼 같은 쪽과 비교하는 자리의 `OP_NotNull`·`OP_IsNull`의 P3·P4·P5(SQLite는 비교의 것을 그대로 둠)입니다.
- 임시 레지스터는 하나씩 반납하지 않고 코드 생성기의 범위가 끝날 때 한꺼번에 반납합니다(`Parse.TempScope`). SQLite가 돌려주지 않고 두는 레지스터는 처음부터 새 레지스터로 받고, 서브루틴을 코딩한 뒤에는 그 전에 받아 쓰는 중이던 것도 다시 쓰지 않습니다. 그래서 같은 명령이라도 레지스터 번호가 SQLite와 다르고, 문장이 쓰는 레지스터가 조금 많을 수 있습니다.
- 프로그램을 마무리할 때 `OP_Goto`로 가는 점프는 그 Goto가 가는 곳으로 바로 가게 고칩니다(앞으로 가는 Goto만, [architecture.md](../architecture.md#코드-생성과-vdbe-피연산자)). 그래서 `EXPLAIN`의 점프 대상(P2, `OP_Jump`의 P1·P3)이 SQLite와 다르고, 건너뛴 Goto만큼 `SQLITE_STMTSTATUS_VM_STEP`이 적게 셉니다.
- collation이 필요한 함수(`SQLITE_FUNC_NEEDCOLL`: `min()`, `max()`, `nullif()` ...)를 부르기 전에 `OP_CollSeq`를 내지 않습니다. SQLite는 호출마다 그 앞에 `OP_CollSeq`를 두고 함수가 앞 명령의 P4에서 collation을 읽는데(`sqlite3GetFuncCollSeq()`), xqlite는 코드 생성기가 collation을 호출의 문맥(`Context.coll`)에 넣습니다. 그래서 `OP_AggStep`·`OP_AggInverse`의 P4는 처음부터 함수 문맥입니다(SQLite에서는 `P4_FUNCDEF`이고 첫 실행이 문맥을 만듦. `EXPLAIN`에는 같게 `max(1)`처럼 나옴). `OP_CollSeq`는 P1이 있을 때만 남습니다. `min()`·`max()` 하나가 집계 함수 밖의 열(맨 열)을 가져올 행을 고르는 집계로, 그 단계가 P1의 플래그를 씁니다. 그런 함수를 부를 때마다 `SQLITE_STMTSTATUS_VM_STEP`이 하나 적습니다.
- GROUP BY 집계는 맨 열(집계 함수 밖의 열)과 그룹에 행이 있다는 플래그를 새 그룹으로 넘어가는 길에서 한 번 채웁니다. SQLite는 행마다 집계 단계 뒤에 `OP_If`로 플래그를 보고 첫 행이면 열을 읽은 뒤 `OP_Integer`로 플래그를 켭니다. 맨 열은 어느 쪽이든 그룹의 첫 행(읽은 순서)의 것입니다. 첫 행의 GROUP BY 값이 모두 NULL이어도(시작할 때의 "이전 그룹" 값과 같음) 새 그룹의 길로 가도록, 플래그를 GROUP BY 값 뒤의 값 하나로 함께 비교합니다. 그래서 `OP_Compare`가 비교하는 값이 하나 많고, 그 짝인 1을 넣는 `OP_Integer`가 처음에 하나 있습니다. 행마다 `SQLITE_STMTSTATUS_VM_STEP`이 둘(맨 열이 없으면 하나) 적습니다. 다음은 SQLite처럼 행마다 봅니다(`select.zig`의 `groupLoadsOnNewGroup()`).
  - `min()`·`max()` 같은 collation이 필요한 집계가 있고 맨 열이 있는 것: 맨 열을 가져올 행을 그 함수가 고릅니다.
  - 맨 열 중에 VIRTUAL 생성 열, 가상 테이블의 열, WHERE의 상수로 정해진 열, 펼친 서브쿼리의 식(`TK_IF_NULL_ROW`)이 있는 것: 열을 읽는 것이 실패하거나(오류가 집계 단계의 것보다 먼저 나올 수 있음) `xColumn`을 부르므로, 그 행의 집계 단계 뒤에 읽는 순서를 지킵니다.
- `ANALYZE`는 `sqlite_stat1`만 만듭니다. SQLite 기본 빌드처럼 `SQLITE_ENABLE_STAT4`가 꺼져 있습니다.
- collation은 SQLite처럼 이름마다 인코딩별 정의를 둡니다. 데이터베이스 인코딩의 정의가 없으면 다른 인코딩의 정의를 그대로 씁니다(UTF-16be, UTF-16le, UTF-8 순). SQLite의 `synthCollSeq()`는 그것을 인코딩 칸에 복사해 두지만, 고르는 정의와 비교할 때의 변환은 같습니다. 한 가지 다른 경우는 응용이 내장 collation(NOCASE 등)을 UTF-8로 지운 뒤 UTF-16 데이터베이스에서 쓰는 것입니다. SQLite는 정의가 없다는 오류를 내고 xqlite는 내장 정의를 씁니다.
- UTF-16 데이터베이스에서 `OP_String8`은 처음 실행될 때 UTF-16 사본을 프로그램의 arena에 만들어 P4로 바꿉니다(C는 `sqlite3DbMalloc()`한 버퍼를 `P4_DYNAMIC`으로).
- 검증 방법은 [testing.md](testing.md)에 있습니다. SQLite의 TCL 테스트 스위트(`xqt tcl`)에서 xqlite만 실패하는 테스트와 그 원인(공유 캐시, 몇 가지 패닉 등)은 [testing.md의 기준선](../testing.md#기준선)에 있습니다.
