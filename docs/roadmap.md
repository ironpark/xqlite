# 다음에 할 일

코드 생성 계층과 VDBE를 C의 구조에서 떼어 내는 작업의 현재 위치와 남은 일입니다. 지켜야 할 규칙은 [AGENTS.md](../AGENTS.md), 지금의 구조는 [architecture.md](architecture.md#코드-생성과-vdbe-피연산자), SQLite와 달라진 바이트코드는 [differences.md](sqlite/differences.md#내부-구현의-차이)에 있습니다.

## 목차

- [지금 위치](#지금-위치)
- [1. 코드 생성 계층에서 남은 것](#1-코드-생성-계층에서-남은-것)
- [2. VDBE에서 남은 것](#2-vdbe에서-남은-것)
- [3. 새 opcode와 최적화](#3-새-opcode와-최적화)
- [검증에서 비어 있는 곳](#검증에서-비어-있는-곳)
- [그 밖의 정리](#그-밖의-정리)
- [일하는 순서](#일하는-순서)

## 지금 위치

작업은 세 갈래입니다.

| 갈래 | 상태 | 된 것 |
| --- | --- | --- |
| 1. 코드 생성 계층 | 큰 것은 끝남 | 타입 있는 빌더, 범위로 반납하는 임시 레지스터, `select.zig`·`where_code.zig`·`expr_code.zig`·`insert.zig`의 구조 개편 |
| 2. VDBE | 대부분 끝남 | opcode 표 하나, opcode별 피연산자 타입, 스레드 디스패치, 커서 종류 공용체 |
| 3. 새 opcode와 최적화 | 시작 단계 | 재귀 CTE의 큐, sorter의 단일 병합, `GROUP BY` 첫 행 작업, 실행되지 않는 `CollSeq` 제거, 점프 스레딩 |

행당 VM 단계 수는 대부분 SQLite와 같거나 적습니다(1만 행, `sqlite3_stmt_status(VM_STEP)`).

| 워크로드 | xqlite | SQLite 3.54.1 |
| --- | --- | --- |
| insert | 28 | 33 |
| scan | 7 | 8 |
| groupby | 11.7 | 13.6 |
| sort | 7.5 | 7.5 |
| pklookup | 24.3 | 28.3 |
| cte | 19 | 24 |
| update | 7.7 | 8.0 |

실행 시간(`xqt bench`, ReleaseFast, 100만 행, macOS Apple Silicon)은 sqlite3 대비 cte 0.44, insert 0.65, pklookup 0.73, scan 0.99입니다. Linux에서는 재지 않았습니다.

## 1. 코드 생성 계층에서 남은 것

모두 바이트코드를 바꾸지 않는 일이라 `xqt planner`의 기록이 그대로 통과해야 합니다.

- **구조 검토를 하지 않은 파일**: `update.zig`, `delete.zig`, `window.zig`, `trigger.zig`, `fkey.zig`, `build.zig`, `pragma.zig`. 네 파일에 한 것처럼 파일마다 먼저 검토해 후보를 뽑습니다.
  - `delete.zig`의 `generateRowDelete()`는 인자가 11개입니다.
  - `update.zig`에는 커서와 그것을 여는 주소가 따로 있는 쌍이 남아 있습니다(`eph_cur`, `addr_open`). `select.zig`의 `SortCtx.sorter`처럼 옵셔널 구조체 하나로 묶을 수 있습니다.
- **`select.zig`**:
  - `multiSelectByMerge()`의 점프 연결. A가 끝남, B가 끝남, A<B, A=B, A>B의 다섯 블록이 `op`를 제각각 검사합니다. `switch (op)` 하나가 "병합 모양" 구조체를 내게 합니다. `.plus(1)` 주소 산술이 명령 배치에 기대고 있어 위험은 중간입니다.
  - `SelectDest.n_pk`는 -1이 "rowid 테이블"입니다. `?u16`으로 바꾸면 `update.zig`도 함께 고칩니다.
- **`insert.zig`**:
  - `autoincrementEnd()`의 `here(v).plus(7)`을 라벨로.
  - 손으로 세는 인덱스 루프 다섯 곳을 (위치, 인덱스)를 내는 반복자로.
  - 인덱스 레코드 레지스터의 관례가 둘입니다. `generateRowIndexDelete()`는 `null`이 "모든 인덱스", `completeInsertion()`은 `.none`이 "건너뜀"입니다.
- **`where`**:
  - `delete.zig`와 `update.zig`가 기본 키를 손으로 읽는 곳을 `where_code.zig`의 `codeLoadPrimaryKey()`로. 도우미를 `expr_code.zig`의 `codeGetColumnOfTable()` 옆으로 옮겨야 합니다.
  - `InLoop`에서 맨 앞 항목에만 뜻이 있는 필드(`i_cur`, `i_base`, `n_prefix`)를 옵셔널 구조체로.
  - `WhereLoop`의 `btree`/`vtab`을 공용체로 바꾸는 것은 플래너(`where_loop.zig`)까지 닿는 일이라 따로 합니다.
- **임시 레지스터 풀**: `Parse`의 풀 상태 네 필드(`temp_regs`, `n_temp_reg`, `i_range_reg`, `n_range_reg`)와 `live_temps`를 구조체 하나로.

하지 않기로 한 것은 다음입니다. 검토에서 값어치가 없다고 나왔습니다.

- `n_err` 검사를 Zig 오류 유니언으로 바꾸기. 오류 뒤에도 코딩을 계속하고 끝에서 확인하는 것이 SQLite의 방식이고, 바꾸면 코드 생성 파일 전체로 번집니다.
- `Expr.op`를 enum으로 바꾸기. 비교가 34개 파일 365곳이고 파서 토큰과 번호를 공유해서, 바꿔도 `switch`가 완전해지지 않습니다.
- `e.left.?` 같은 체인에 접근자 달기. 언랩의 이름만 바뀝니다.
- `SelectDest`를 목적지 종류의 공용체로 바꾸기. 종류를 제자리에서 바꾸는 곳(`EphemTab` → `Table`)이 있습니다.

## 2. VDBE에서 남은 것

- **`Mem`**: 소유권을 enum으로, 값을 태그 붙은 공용체로. 지금은 C처럼 플래그 비트와 겹쳐 쓰는 필드입니다.
- **`api.zig`**: C ABI 함수를 그대로 옮긴 층 아래에 Zig API 층을 두기.
- **`OP_Column`**: 본문이 길어 빠른 경로와 느린 경로로 나누기. `xqt bench`의 `wide`·`overflow`로 전후를 잽니다.
- **함수 사이를 건너는 언랩**: `addr_fill_sub.?`와 `csr_app.?`이 11곳입니다.
- **작은 것**: 슬라이스를 받는 `atoF`, `nextOpcode` 반복자, `halt`의 `if (v.read_only) return;`.

## 3. 새 opcode와 최적화

VM 단계 하나는 몇 ns이고, 많은 워크로드에서 B-tree와 레코드 작업이 시간을 지배합니다. 지난번에 행당 1~2단계를 줄인 변경은 실행 시간으로 2~3%였고, 같은 측정에서 sqlite3 기준값이 3~6% 흔들려 잡음과 구별되지 않았습니다. 그래서 단계 수를 줄이는 후보보다 B-tree 작업을 줄이는 후보가 먼저입니다.

아래 효과는 검토에서 `EXPLAIN`으로 센 것이고 실행 시간은 재지 않았습니다.

| 순서 | 후보 | 효과 | 위험 |
| --- | --- | --- | --- |
| 1 | `ORDER BY ... LIMIT`의 top-N 힙 커서 | 버려지는 행마다 B-tree 작업 2번(`Last`, `IdxLE`), 받는 행마다 3번(`Delete`, `MakeRecord`, `IdxInsert`)이 사라짐 | 같은 키의 행은 (키, 순번) 순서를 지켜야 함 |
| 2 | 코루틴과 큐 루프 돌리기 | 루프 끝의 행당 `Goto` 제거: cte 19단계 중 2, insert 28단계 중 3 | 새 opcode 둘. `scanstatus`의 루프 주소가 움직임 |
| 3 | `INSERT ... SELECT`를 `storeRow()`의 목적지로 | 바깥 코루틴이 사라짐: 행당 28단계 중 4 | 큰 변경. 복합 SELECT에는 서브루틴이 필요 |
| 4 | 코루틴의 출력 레지스터를 바로 읽기 | `Copy` 제거: cte 행당 2 | 비교가 입력 레지스터에 친화성을 제자리 적용하므로 산술과 집계 인자로 제한 |
| 5 | UPDATE·DELETE의 행당 `Once`(늦게 여는 커서)와 rowid `IsNull` | 10단계 중 1~2 | 늦게 여는 이유가 WHERE 루프의 커서와 겹치지 않기 위해서라 옮길 때 주의 |
| 6 | 리터럴만 든 `IN` 목록의 임시 테이블을 머리말로 | 행당 3단계(`BeginSubrtn`, `Once`, `Return`) | 리터럴 목록에만 |

1번은 먼저 `xqt bench sort`의 sqlite3 대비 비율을 재고, 나쁘지 않으면 하지 않습니다. 재귀 CTE의 큐 커서(`src/vdbe/queue.zig`)가 같은 방식의 선례입니다.

기각한 것은 다음입니다.

- 열과 상수의 비교를 합친 opcode, 조건을 검사하는 `Next`. 스캔 행당 5단계 중 1이고, 비교 여섯 가지에 친화성과 collation이 곱해집니다.
- WHERE에서 읽은 열을 결과에 다시 쓰기. SQLite가 없앤 열 캐시를 되살리는 일이고, 친화성이 레지스터를 제자리에서 바꿉니다.
- 기본 키 조회의 머리말 줄이기. 10단계로 SQLite와 같고, `step`·`reset`·탐색 비용에 비해 `Goto` 하나입니다.
- 죽은 명령을 지우고 번호를 다시 매기는 단계. 실행 경로에 죽은 명령이 사실상 없고, `scanstatus`와 EQP의 주소를 함께 옮겨야 합니다.
- `storeRow()`의 `record` 옵션과 `UPDATE FROM`의 NULL 건너뛰기를 세 호출부에서 통일하기. 명령이 줄지 않고 늘어납니다.

바이트코드를 바꿀 때는 [AGENTS.md](../AGENTS.md)의 순서를 따릅니다. 바꾸기 전 빌드를 따로 두고 `xqt planner --base 예전-xqlite -v`로 차이를 본 뒤 `--record`로 기록을 갱신하고, [differences.md](sqlite/differences.md#내부-구현의-차이)에 한 줄을 더합니다.

## 검증에서 비어 있는 곳

- **가상 테이블에 쓰기** (`OP_VUpdate`): `xqt planner`에도 `EXPLAIN` 대조에도 닿지 않습니다. 셸에 쓰기 가능한 가상 테이블 모듈이 없어서입니다. `insert.zig`를 다시 손대기 전에 테스트용 모듈을 넣습니다.
- **VM 단계 수 재기**: 위 표는 `libxqlite3`에 링크한 일회용 C 프로그램으로 쟀고 저장소에 없습니다. `xqt bench`에 단계 수를 함께 내는 옵션을 넣습니다.
- **벤치의 잡음**: 3% 안쪽의 차이는 지금 방식(다섯 번 중 가장 빠른 값)으로는 구별되지 않습니다. 두 바이너리를 번갈아 여러 번 재는 방식이 필요합니다.
- **planner의 질의당 60초 제한**: 기계가 바쁠 때 Debug 빌드의 느린 윈도 질의가 시간을 넘겨 `window.txt`에서 `res` 실패가 났다 사라집니다. `code`와 `eqp`가 0이고 다시 돌려 사라지면 이것입니다.
- **문장당 레지스터 수**: 범위로 반납하게 바꾼 뒤 얼마나 늘었는지 재지 않았습니다. 검토에서 본 한 예(pklookup)는 18개로 SQLite의 19개보다 적었습니다.
- **재귀 프레임 크기**: `codeTarget()`과 `condJump()`의 프레임에서 `Expr`를 빼려고 `noinline`을 붙였지만 프레임 크기는 재지 않았습니다. `wasm32`에서 깊이 1000의 식으로 확인합니다.
- **`codeIndexLoop()`의 닿지 않는 분기**: 메모리 부족 경로 둘입니다.
- **`zig build test-wasi`**: 이 기계에 `wasmtime`이 없어 돌리지 못했습니다. CI에서만 돕니다.

## 그 밖의 정리

- `docs/c-api.md`의 크기 표에서 ReleaseFast와 Debug 행은 다시 재지 않은 예전 값입니다.
- `xqt tcl`의 "unfreed mem"이 예전 빌드에도 있던 것인지 확인하지 않았습니다.
- `ORDER BY`가 없는 결과의 행 순서는 지금 SQLite와 같게 두고 있습니다. 실행 계획을 바꾸는 작업에서 케이스별로 풉니다.

## 일하는 순서

지금까지 통한 순서입니다.

1. **검토 먼저**: 파일마다 읽고 후보를 뽑습니다. 후보마다 위치, 바뀐 뒤의 모양, 크기, 바이트코드가 바뀌는지, 위험을 적습니다.
2. **바이트코드를 바꾸지 않는 것부터**: planner 기록이 그대로 통과하는지로 정확히 검증됩니다.
3. **케이스가 얇으면 케이스부터**: 고칠 함수의 분기를 덮는 planner 케이스를 먼저 쓰고 지금 코드로 기록한 뒤에 고칩니다(`tools/planner/range.txt`가 그렇게 만든 것입니다). planner가 닿지 않는 경로는 바꾸기 전 빌드와 `EXPLAIN`을 직접 대조합니다.
4. **바이트코드를 바꾸는 것은 따로**: 한 번에 한 가지만 바꾸고, 바꾸기 전 빌드와의 차이를 종류별로 분류해 의도한 것뿐인지 봅니다.
5. **끝나면 전체 단계**: `zig build check check-matrix -Dfuzz=true`. 실행 경로를 건드렸으면 `zig build wasm`과 `zig build test-pkg`도 돌립니다.
