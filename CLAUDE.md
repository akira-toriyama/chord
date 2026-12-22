# CLAUDE.md

この repo で作業するための指示。

## 文書

文書は、Claude への指示であるこのファイルを除いて英語だけで書き、コードを先に置く。fleet の
[doc-consistency policy](https://github.com/akira-toriyama/.github/blob/main/docs/doc-consistency-policy.md)
に従う（翻訳は保存しない。事実はコードと CLI にあり、文書はそこを指す）。

## これは何か

`chord` — macOS 用の、キーボードとマウスの global hotkey daemon。1 つの考えを中心に作っている:
**どの binding も、入力の chord（和音）である**。和音の「音」になれるのは、modifier key、普通の key
（F13–F24 を含む）、マウスの button（side1/side2 を含む）、scroll wheel の delta。それぞれの chord は、
4 つの action のどれかに対応する: 置き換えの key を post する、shell command を実行する、入力を吸収する、
名前付きの状態変数を書き換える（v2 — Karabiner 式の leader key の mode を可能にする）。

設計の上では [wand](https://github.com/akira-toriyama/wand) の兄弟にあたる: Swift 6、macOS 26+、
3 層の hexagonal な分割。wand との違いは trigger にある。chord は **離散的な event + 1 段の状態** で、
key-down / button-down の 1 つで即座に発火する。ただし、binding は名前付きの変数 1 つを発火の条件にでき、
その変数は、別の binding がそれより前の離散的な event で設定したものでもよい。wand は *gesture の列* を
扱う。状態の範囲は意図して狭くしている: 平らな `[String: Int]` の store、変数 1 つの等値の述語、入れ子の
mode は無し。本物の状態機械が要るものは、wand（または HID 層の Karabiner-Elements）に置く。

実装: chord は、古い Carbon の `RegisterEventHotKey` API ではなく **CGEventTap** を使う。F21–F24
（Carbon の virtual keycode が無い）、マウスの button、scroll wheel の event のすべてを OS の水準で
bind できるのは、このためである。代償は、一度だけの Accessibility の許可（加えて、opt-in の v-key の
vendor HID 経路のための、条件付きの Input Monitoring の許可。v-key の binding が設定されているときだけ
求める。`VKeyHIDSource` / `Controller.configDeclaresVKeys` を参照）。

## ビルドと実行

```sh
swift build                  # compile (CommandLineTools works)
swift test                   # tests — needs Xcode (Swift Testing); fails on CLT
.build/debug/chord --help    # smoke test
.build/debug/chord config --validate
```

test の toolchain の制約は wand / facet と同じ。CommandLineTools だけでは test を実行できない（XCTest も
Swift Testing も入っていない）。完全な Xcode か CI が test を受け持つ。手元での合格線は `swift build`。

`@main enum ChordApp` は [Sources/ChordApp/Main.swift](Sources/ChordApp/Main.swift) にある
（`main.swift` の top-level code ではない）。test target の `@testable import` が動き続けるようにする
ためで、CLIDispatchTests が Swift Testing で CLI を test できるのは、これに支えられている。
**`main.swift` というファイルを再び作らない** — wand / facet / ws-tabs と同じ落とし穴。

## 正本の参照先

下の層ごとの規則の前に見る、全体にまたがる文書が 2 つある:

- **[docs/glossary.md](docs/glossary.md)** — chord の正規の語彙。1 つの概念に 1 つの名前を保つための
  辞書（input と action の区別をぼかす裸の「alias」や、「state-store」と「variables」の混在などを許さない）。
  各項目には `Don't call it:` の欄があり、PR の review で即座に NG とする語の根拠になる。
  **用語を作る・改名するコードの変更は、同じ PR でこれを更新する**（PR template の glossary の checkbox を
  参照）。
- **[docs/non-goals.md](docs/non-goals.md)** — chord が **意図して持たない** 機能と、それぞれを
  考え直すきっかけ。隣の project（skhd / skhd.zig / Karabiner / ZMK）について「chord はこれを取り込むべきか」
  という議論が繰り返されるのを止める。

実装の task と roadmap は、furrow の tracker
（[`akira-toriyama/projects`](https://github.com/akira-toriyama/projects)）にある。
正本 → §ロードマップの board と task の管理。

## 見ただけでは分からない制約 — 編集の前に読む

### 層の規則（この project の背骨）

- **3 層は譲れない**: `ChordCore` は純粋な logic（AppKit なし / CGEvent なし / AX なし）。
  `ChordAdapterMacOS` は OS を包み（CGEventTap、AX の許可の prompt、NSWorkspace による frontmost の追跡、
  CGEvent の post）、それらの型が現れる *唯一の* 場所である。`ChordAdapterTest` は、matcher を端から端まで
  test するための合成の相方。層をまたぐことは、必ず、protocol が欠けていることを意味する。
- **`EventSource` が継ぎ目である**:
  [Sources/ChordCore/EventSource.swift](Sources/ChordCore/EventSource.swift) が protocol を宣言し、
  Controller は `EventSource` しか見ない。本物か合成かは app の起動時に選ぶ。event の入力の方式を新しく
  足すことは、Adapter の module に `EventSource` の準拠型を新しく足すことであり、Core の中の `#if` では
  決してない。
- **`MotionSource` は 2 つ目の継ぎ目で、別のままにする**
  （[Sources/ChordCore/MotionSource.swift](Sources/ChordCore/MotionSource.swift)）。
  `action-drag-scroll` だけのための、pointer の相対的な動き。`EventSource` に畳み込まないのは、動きが
  その protocol の性質をどちらも持たないからである: 動きは Matcher に決して届かず、arm されている間は
  どの event も無条件に consume されるので、consume/pass の戻り値は意味を持たない。下の drag-scroll の節を
  参照。
- **EventSource は callback に基づき、AsyncStream ではない**。CGEventTap の callback は tap の run loop で
  発火し、consume / pass の判断を *必ず* 同期で返さなければならない。AsyncStream はこの経路に合わない形で
  ある。消費側が event を引き出すころには、OS はもうそれを別の場所へ届けている。この継ぎ目を
  「現代化」しない。

### consume / pass の背骨 — 退行させない

どの binding も、元の event を *飲み込む* ことに存在理由がある。以下のすべては、この契約に依存する:

- 判断は **tap の callback の中で**、同期で、tap の run loop の thread の上で行う。handler の closure
  [Controller.handle(_:)](Sources/ChordApp/Controller.swift) は、そこから inline で呼ばれる。
- v2 は、契約を **down/up の対の consume** に広げた: down を飲み込んだら、対応する up も飲み込む
  （Controller の `pendingUps` の表で追う）。OS はどちらの半分も見ない。この対が無いと、OS は、押されるのを
  見ていない key の「幽霊の」key-up を受け取る。詳しくは、下の「key-up と対の consume」の節を参照。
- `ActionDispatcher.postKeys` は合成の event を `.cghidEventTap` 経由で post するので、自分の tap が、
  戻ってくるそれを見る。無限 loop を避けるため、dispatcher はすべての合成の event の
  `.eventSourceUserData` に `EventTap.syntheticUserData` の印を付ける。callback は、それらが matcher に
  入り直す前に短絡させる。
  （[Sources/ChordAdapterMacOS/EventTap.swift](Sources/ChordAdapterMacOS/EventTap.swift)、
  [Sources/ChordAdapterMacOS/ActionDispatcher.swift](Sources/ChordAdapterMacOS/ActionDispatcher.swift)）
- [Sources/ChordCore/Matcher.swift](Sources/ChordCore/Matcher.swift) の **`Matcher` は値型である**。
  その中に可変の状態を埋めない。tap の thread の handler は `Self.sharedMatcher`（`matcherLock` で守られた
  `nonisolated(unsafe)` の slot）を読み、main actor の Controller は `publishMatcher()` で書く。lock の
  区間はどちらの側でもごく短い。queue や actor に置き換えない — tap の thread は await できない。
- **最初に一致したものが勝つ**。binding は `config.toml` の文書の順に評価する。matcher は意図して
  「最良一致」にしていない。順番はユーザーがすでに決めている。

### `chord config --show` と chord.bindings.v4 の schema

- **JSON の出力が契約であり**、plain text の出力は人間のためだけのもの。schema は
  [docs/schema/chord.bindings.v4.json](docs/schema/chord.bindings.v4.json) にあり、これが権威である。
  wire format を変えるときは、[Sources/ChordCore/Schema.swift](Sources/ChordCore/Schema.swift) と
  schema のファイルの両方を同じ commit で更新する。そうしないと、利用者に見せている契約が静かにずれる。
  置き換えられた v1 / v3 の JSON ファイルは、履歴として `docs/schema/` の下に残している。
  **それらは編集しない** — 新しい作業は v4 に向ける。（v2 の独立したファイルは一度も公開していない。
  v1→v3 の飛びは生きた schema の中で起きた。今のものは v4。）`ConfigWarning.Kind` を足すときは、3 つの
  登録先を一緒に動かす: Swift の enum、v4 の schema の `dropped.kind` の enum、glossary の表。
  `scripts/check-warning-kind-sync.sh` が build 前の番人で、`ConfigWarningKindSyncTests` が
  compile されるほうの番人である。
- **利用者の pin の指針**: この schema を組み込む外部の repo は、`…/main/…` ではなく **tag の付いた URL**
  （`…/v0.8.0/…`）に pin する。`main` は足元で動くが、tag は動かない。さらに確実なのは、ファイルを利用者の
  repo に取り込むこと（`docs/external/chord.bindings.v4.json`）。この助言は schema の `description` の欄
  にも写す（schema を予備知識なしに読む将来の利用者のための、唯一の正本）。
- **`ConfigWarning.Kind` の raw value、または schema の enum の値（trigger.kind、action.kind、
  dropped.kind、side_requirement、modifier_token）の改名は、schema の major bump である**（例: v4 → v5）。
  それらの enum に新しい値を足すことは、既存の利用者が未知の値を穏当に扱うなら前方互換である。schema の
  文書がそう言っているので、それを守る。（`action.kind = "drag-scroll"` はこの方法で足され、v4 のまま
  だった。）
- **stdout と stderr の分離は厳格である**: `config --show --json` は JSON を stdout に、警告と log の行は
  すべて stderr に出す。chord が同じ stream に警告を出したせいで `chord config --show --json | jq …` が
  壊れることは、決してあってはならない。
- **`modifier_sides` は論理的な modifier ごとであり、平らではない**。理由: canon Q1-2 — 利用者のコードを
  きれいに保つ（「ctrl が押されているか」の確認が、`ctrl|lctrl|rctrl` の OR ではなく、欄 1 つの参照で済む）。
  平らにしない。
- **`apps: null` と `apps: []` の意味の違い**。`null` = ユーザーが `apps` を書かなかった（すべての app に
  一致する）。`["*"]` は loader が `null` に畳む。`apps: []`（空の配列）は `Matcher.appsAllow` まで落ち、
  そこは allowlist も除外も無いと `false` を返す。つまり、その binding はどの app でも決して発火しない。
  これはほぼ確実にユーザーの間違いで、binding を 0 にする便利な書き方ではない。設定として扱わず、指摘する
  （TODO: 警告の kind）。
- **`dropped[]` は `--include-dropped` に関わらず埋まる**。flag が決めるのは text の表示だけ。機械の利用者は
  常に drop を見る。
- **`chord daemon --reload --dry-run` は純粋な parser + differ である** — DNC の通知を post せず、daemon の
  状態に決して触れない。diff は、動いている daemon が `loadConfig` のたびに `/tmp/chord-loaded.json` に
  書く snapshot に対して計算する。snapshot が無ければ（この boot で daemon が一度も動いていない）、
  すべての binding が「added」として現れ、状況を説明する `note:` の行が付く。binding は `name` で
  突き合わせるので、番号の振り直し（上への挿入による行のずれ）は決して変更として現れない。現れるのは
  意味のある欄の差分だけである（`BindingsSchema.semanticallyEqual` は `index` / `source_line` を無視する）。
- **`chord config --validate --json` は同じ Document を使い回し**、任意の `validation` の block
  （`ok` / `strict` / `parsed_counts` / `dropped_count` / `warning_count` / `undefined_aliases`）を足す。
  `config --show --json` はこの block を含まない。この欄は schema で任意と文書化されているので、どちらの
  出力も有効な v4 の文書になる。`ok` の flag は `--strict` をすでに織り込んでいるので、利用者は件数から
  計算し直さず、`validation.ok` で分岐すればよい。exit code は `validation.ok` に一致する（0 か 1）。
- **安定した並び順**: JSONEncoder は `.sortedKeys` を使うので、出力は diff に向く。挿入順に切り替えない。

### Alias（`[action-aliases]` と `[input-aliases]` の表）

元の v0.5 の 1 つの `[aliases]` の表は、v0.6 で **意味の違う 2 つの表** に分かれた:

- `[action-aliases]` → `action-shell` の中の `@name` の参照（元の `[aliases]` だったもの）
- `[input-aliases]` → `input = "..."` の中の `$name` の参照（modifier の組に名前を付ける。v0.6 で新設）

`[aliases]` は死んでいる — 再び持ち込まない。v4 の schema の `ConfigWarning.Kind` の値は新しい名前を持つ
（`action-alias-non-string`、`input-alias-non-string` など）。規則:

- **表ごとの、平らな name → string の参照**。どちらも `string` の値だけを受け付け、ほかのものは警告を
  出して drop する（`action-alias-non-string` / `input-alias-non-string`）。
- **`[action-aliases]` は `action-shell` だけに効く**。`action-keys` は `InputParser` で parse され、
  `@name` を未知の token として扱う（既存の parse error の経路で binding を drop する）。canon は、
  `action-keys` での再利用が要らないことを確認した。
- **`@name(args)` は chord 0.9.0 から使える** — alias の本体が `{{1}}` / `{{2}}` の placeholder を使い、
  呼び出し側が位置引数を渡す。形の崩れた呼び出し（引数の不足、括弧の不一致）は `action-alias-call-error` と
  して現れる。本体に placeholder が無いときは、0.9.0 より前の「単一の token の `@name` だけ」の規則が今も
  効く。
- **`[input-aliases]` の規則**: 名前は、組み込みの modifier token（`cmd`、`ctrl`、`shift`、`opt`、`fn` と、
  その L/R の接頭辞付きの形）を隠してはならない。衝突すると `input-alias-shadows-modifier` になる。本体は
  組み込みの token だけで作る。alias の参照の入れ子は無い（= 作りの上で循環が起きない）。
- **未定義の `@name` は、警告を出して binding を drop する**。書式は canon が求めたとおりの、次のもの:
  ```
  warning: binding 'NAME' (config.toml:LINE) references undefined alias '@xyz'; binding dropped
  ```
  末尾の `(config.toml:LINE)` は `Toml.Row.span` から来る。`Toml.parse` が返すそれぞれの `[[X]]` の row は
  `Toml.Row` で、header の `SourceSpan` を持つ（swift-toml-edit 2.0.0）。行は parse の時点で解決し
  （`row.span?.line`）、明示の値として binding / 警告に渡す。desugar で合成した row も、元の row の行を
  同じように引き継ぐ。これは、古い合成の dict の key `__line__`（`TOML.lineKey`）を置き換えた。その key は、
  すべての利用側が読み飛ばす必要があり、ユーザーの key が隠すこともできた。型の付いた `Row` の field は
  衝突せず、row を複製するときは値の copy に乗って運ばれる。
  （#148 / #138-E。）
- Controller の起動 / reload の log の行は、bindings / fallbacks / dropped の合計と並べて、alias の数と
  `undefined-aliases=N` を出す。だから `tail -f /tmp/chord.log` 1 つで、`config --validate` を実行し直さずに
  config の全体の状態が見える。

### Fallback（`[[fallbacks]]` の節）

- **2 段の照合**: `Matcher.find` は、まず `[[bindings]]` を文書の順に、最初に一致したものが勝つ形でたどり、
  外れたら `[[fallbacks]]` を同じようにたどる。2 段目が動くのは、1 段目が何も生まなかったときだけ。
- **wildcard の primary key `*` は `[[fallbacks]]` の中だけで合法である**。parser
  （`InputParser.parse(_:allowWildcard:)`）は、普通の `[[bindings]]` の row では `*` を拒むので、1 つの
  binding が誤ってすべての key を飲み込むことは決してない。`Config.parse` が節ごとに flag を切り替える。
- **`.anyKey` はキーボードの event だけに一致する** — マウスと scroll の event が wildcard を満たすことは
  決してない。マウスの fallback は v1 で検討し、明示的に先送りした（canon の v1 の用途はキーボードだけ）。
- **用途**: 「ULTRA_LL が未定義の key で発火したら音を鳴らす」 — canon の effect による feedback。以前は、
  上流の daemon の、重複を hard error にする動作に合わせて、4 つの modset × 約 30 の key を手で列挙して
  いた。今は modset ごとに `[[fallbacks]]` の row 1 つで足りる。

### 状態機械（v2 — Karabiner 式の leader key）

- **store は `ChordCore` の `VariableStore` である**
  （[Sources/ChordCore/VariableStore.swift](Sources/ChordCore/VariableStore.swift)）。平らな
  `[String: Entry]` を自前の `NSLock` の内側に包む `final class`（`@unchecked Sendable`）。
  **所有は ChordCore だが、動かすのは Controller** である — Controller.swift にある module の global
  `let variableStore = VariableStore(scheduler: DispatchStateScheduler())`。（並行性に敏感な logic を直接
  unit test できるように、Controller の古い file-private の global から切り出した。）tap の thread での
  読み取りは `variableStore.snapshot() -> StateSnapshot`（lock の下で取った、dict の値型の copy）を通り、
  Matcher はそれを `Matcher.Event.state` で受け取る。書き込みは
  `variableStore.set(name:value:holdWhile:timeoutMs:)`、`toggle(name:)`（1 つの lock の区間の中での、
  atomic な 0↔1 の反転）、`extendTimer(name:)`（B-α の、使うたびの reset）を通る。public な method は
  すべて、本体の全体で lock を取る。lock の区間が callback を包むことは決してない。
  **actor に置き換えない** — tap の thread は `await` できない。
- **Action.setVariable / Action.toggleVariable は Controller が横取りする**。ActionDispatcher ではない。
  状態の所有は App 層のもの（App 層が store を動かす）で、Adapter には変数の store を知る正当な理由が無い。
  dispatcher の `case .setVariable` の経路は、そこを直接動かす test のための安全網で、debug log を出すだけの
  no-op である。
- **設定していない変数は 0 と読める**。`Condition.variable(_, equals: 0)` が、「mode は解除された」を
  確かめる慣用の形である。`variableStore.set(...)` で 0 を書くと entry が消える。dict に 0 の key は
  溜まらない。
- **`hold-while` が寿命である**。`hold-while = "cmd + opt"` を付けた binding の `action-set-var` は、変数を
  その modifier mask に結び付ける: OS 側の modifier の状態が mask を満たさなくなると
  （`Modifiers.isStillHeld(in:)` で判定）、Controller が flagsChanged の event を
  `variableStore.clearStale(currentMods:)` に渡し、それが entry を消す。`hold-while` が無ければ、変数は
  明示の `action-set-value = 0` の書き込みまで残る。
- **`isStillHeld(in:)` は余分な modifier を許す**。`matches(event:)` とは別物である: 押したままの cmd+opt の
  上に shift を足しても、`hold-while = "cmd + opt"` の変数を消してはならない。ユーザーは「mode を抜ける」
  ことを示す操作を何もしていないからである。左右を厳格に見る bit（`.lcmd`、`.rshift`、…）はその側を
  求め、どちらの側でもよい bit（`.cmd`）はどちらも受け付ける。
- **reload はすべてを消す** — `variableStore.reset()`（状態の dict とその timer）と、pending-up の表。
  reload は、変数を持っていた binding を消したかもしれず、そうなると誰も消せない entry が残る（静かな
  leak）。config の loader と同じ方針: reload = まっさらな状態。
- **状態は意図して狭い**: 変数 1 つの等値（`Condition.variable`）か、等値の AND の連言
  （`Condition.conjunction`。`when-vars = { a = 1, b = 2 }` から作る。chord 0.9.0+）。今も
  **OR なし、NOT なし、入れ子の mode なし** で、状態を書き出す条件も無い（binding は `set-variable` /
  `toggle-variable` をするか、`when-var` / `when-vars` を条件にするかができるが、条件の述語そのものは状態を
  変えられない）。これは canon の移行での実際の leader key の用途に合い、parser の範囲を限られたものに保つ。
  それより豊かなものは、wand か Karabiner に置く。
- **`action-toggle-var`（`Action.toggleVariable`）** は、押すたびに変数を 0 と 1 の間で反転する（0 でない
  値はすべて 0 になる）。`setVariable` と同じく、dispatcher ではなく Controller が横取りする。
  `variableStore.toggle(name:)` を通るので、読みと書きは 1 つの lock の区間に収まる。hold-while / timeout は
  効かない。寿命は「次の toggle まで」。

### 変数の寿命 — `hold-while-timeout`（chord 0.4.0）

- **`hold-while`** は、変数を押したままの modifier mask に結び付ける。役に立つのは、打鍵をまたいで
  modifier が OS の水準で物理的に押されたままのときだけ。プログラムできるキーボードの多く（左右を厳格に
  区別する chord を atomic に出す ZMK の macro、Karabiner の complex_modifications）は、primary key の間で
  modifier を離すので、`hold-while` は、次の primary が届く前に変数を消してしまう。それらの環境で、
  `keyDown` の直後に長さ 1-2ms の flagsChanged の遷移を観測して確かめた。
- **`hold-while-timeout`** は、無操作の timer による寿命である。`VariableStore` は、注入された
  `StateScheduler` protocol を通して timer を予約する。production の `DispatchStateScheduler` は、
  `"chord.state.timer"` という label の専用の serial queue（qos `.userInitiated`）の上で、1 回だけの
  `DispatchSourceTimer` を使う。期限が来ると、store の private な `timerFired(name:)` が lock を取って
  entry を消す。（これは、古い `stateTimerQueue` / `sharedTimers` / `Controller.timerFired` /
  `cancelTimerLocked` という Controller の global を置き換えた。）B-α の「使うたびに reset」: 同じ変数を
  条件にする binding はすべて、戻る前に `variableStore.extendTimer(name:)` を呼ぶ。長く続く編集の session が
  timeout することはない。
- **排他**: `hold-while` と `hold-while-timeout` の両方を書いた binding は、parse の時点で drop する。
  この 2 つは、同じ変数に別の寿命を選ぶものだから。
- **片付けの経路は timer を取り消す**: reload（`VariableStore.reset()`）、modifier を離すこと
  （`clearStale(currentMods:)`）、明示の消去（`action-set-value = 0`、つまり値 0 の `set(...)`）は、
  どれも timer を取り消す（private な `cancelTimerLocked`）。遅れた発火が古い状態を書き換えないように
  するため。
- **全体の既定値は無い**。`action-set-var` の binding は、それぞれ自分の timeout を宣言する。Vim の
  global な `timeoutlen` は、知られた悩みの種である。leader が違えば、使い心地の要求も違う（window 管理の
  snap = 速い、編集の leader = 遅い）。

### key-up と対の consume（v2）

- **EventTap.mask は、down の event に加えて `keyUp` と 3 つの `*MouseUp` の変種を含む**。
  `flagsChanged` は最初から mask にあった。v2 は、それを `makeInputEvent` で捨てずに、
  `EventKind.modifiersChanged` を通して状態の片付けの経路に回す。
- **B1 の契約 — 対の up の暗黙の consume**: Controller は down の event を consume すると、その binding を、
  `Trigger` だけを key にした `pendingUps` の表に登録する。up が届くと、表の entry を取り出して consume
  する（OS は down を見ていないので、up だけを送ると、OS が幽霊の key-up の状態に残る）。binding に
  `onUpAction` があれば、この時点で発火する。
- **key は Trigger だけで、(Trigger, Modifiers) ではない**。ユーザーは down と up の間に modifier を
  離すことがある（`j` より先に `cmd` を離す）。そのとき up の event は、down と違う modifier mask を持つ。
  trigger だけで突き合わせれば、対が崩れない。
- **`onUpAction` は任意である**。primary の action しか無い binding でも、対の up は consume される。
  `action-*-on-up` の宣言が無くても up を飲み込むのは、これも B1 の一貫性のためである。
- **`EventKind.modifiersChanged` は matcher に決して届かない**。Controller は matcher に問う前に
  `event.kind` で分岐し、flagsChanged の event を直接 `variableStore.clearStale(currentMods:)` に回す。
  matcher が見るのは `.down` だけ。（up の event は pending-ups の経路を通り、matcher には決して行かない。）

### Drag-scroll（chord 3.0.0+ — pointer の連続した動きを扱う唯一の機能）

`action-drag-scroll = true` は、押している間、cursor を固定し、pointer の動きを scroll に変える。
**長さを持つ唯一の action** であり、制約はすべてそこから来る。

- **1 つ目の mask を広げるのではなく、2 つ目の CGEventTap を使う**
  （[Sources/ChordAdapterMacOS/MotionTap.swift](Sources/ChordAdapterMacOS/MotionTap.swift)）。
  動きは高頻度（実測で約 96 回/s）で、mask に入れた tap があると、WindowServer はその 1 つ 1 つを chord に
  往復させる。そこで motion tap は、(a) **config が drag-scroll の binding を宣言しているときだけ作り**
  （`Controller.maybeStartMotionSource` が `configDeclaresDragScroll()` を条件にする。
  `maybeStartVKeySource` と同じ形）、(b) **trigger が押されている間だけ `tapEnable` する**。キーボードだけの
  config は何も払わず、drag-scroll の config も drag の間以外は何も払わない。`EventTap.mask` に
  `mouseMoved` を足してこれを「単純化」しない。
- **動きを consume しても cursor は止まらない。** WindowServer は、session tap より上流の HID stream から
  pointer を動かす。cursor が止まっているのは、event のたびに `CGWarpMouseCursorPosition` で anchor に
  戻しているからである。実測: マウスを物理的に動かさずに 100 回 warp しても、tap から見える `mouseMoved` は
  **0** 件だった。だから warp が自分に入力を与えることはなく、delta は本当の hardware の delta のままで
  ある。
- **warp を使い、`CGAssociateMouseAndMouseCursorPosition(false)` は使わない。** 切り離しは process の外の
  global な状態で、drag の途中で crash すると、ユーザーの pointer は logout まで死んだままになる。warp の
  途中の crash は、warp が止まるだけで済む。
- **mode は Controller が所有する**。`setVariable` / `toggleVariable` と同じで、理由も同じ: 寿命を持つのは
  App 層の状態であって、OS への作用ではない。`ActionDispatcher` の `.dragScroll` の case は、log を出す
  だけの no-op の安全網。
- **session の key は、binding の trigger ではなく EVENT の trigger である** — `[[fallbacks]]` の row は
  `.anyKey` を持つが、その release は具体的な `.key(code)` として届く。`pendingUps` の key がそうなって
  いるのと同じ理由。
- **固着から抜けるどの出口も、機能そのものより重要である。** trigger より長く生きる mode は cursor を固定
  し、ユーザーには押せるものが何も無い。出口は 5 つあり、どれも欠かせない: 対の release、
  `action-drag-scroll-max-ms` の watchdog（既定 30s。dongle が抜かれたときなど、決して届かない release の
  edge に上限を付ける）、reload、`daemon --pause`、daemon の停止。`handleKeyUp` は
  **無条件に、pending-up の表を見るより前に** mode を閉じる。entry があるかどうかも、その action も、
  判断の根拠として信頼できないからである。down と up の間の reload は表を消し、*別の* binding に一致し直した
  autorepeat（frontmost の app が変わった、条件の変数が反転した）は entry を上書きする。以前はどちらも、
  watchdog まで cursor を固定したままにした。`stopDragScroll` は trigger で範囲を限るので、何も所有しない
  release は no-op になる。`chord query --status` は `drag_scroll` を報告するので、固着を外から診断できる。
- **mode に書き込む thread は main の 1 つだけである。** tap の callback、vkey の run-loop source、
  `@MainActor` の制御の経路は、もともとそこで動き、watchdog は明示的にそこへ移る（`onMain`）。以前のように
  timer 自身の queue で発火すると、disarm が *後継の* session に当たることがあった — 表の上では生きて
  いるのに、何も捕まえていない。`dragScrollLock` が残っているのは、`dragScrollStatus()` が main の外、
  query の socket の queue で答えるため。
- **motion source が install されなかった drag-scroll の binding は consume しない。**
  `maybeStartMotionSource` は成否を記録し（`setMotionAvailable`）、`startDragScroll` は capture が無いと
  `false` を返し、`handle` は event をそのまま流す。実行できないことが分かっている action のために key を
  飲み込む — しかも `query --status` は何も所有しない mode の名前を出す — のは、bind しないより悪い。
- **autorepeat で anchor を取り直してはならない。** `startDragScroll` は trigger ごとに idempotent である。
  typematic の tick のたびに anchor を取り直すと、固定した位置が画面の上を歩いていく。
- **動きは matcher を短絡するので、`extendTimer` も通らない。** `handleMotion` は、drag-scroll の binding が
  条件にしている変数の timer を延ばす（250 ms に 1 回に抑える）。そうしないと、`hold-while-timeout` の条件の
  下での長い drag は、scroll の途中で自分を打ち切る。
- **pixel 未満の端数は event をまたいで持ち越す**（`DragScrollAccumulator`）。
  `action-drag-scroll-speed < 1` がそもそも動くのは、これだけが理由である。軸の filter は、使わない軸を
  溜めずに **捨てる**。
- **parse の時点で拒むもの**（すべて `drag-scroll-parse-error`）: 対の release が無い trigger
  （`scroll.*`、modifier だけ）、`passthrough`、その row のほかの `action-*`
  （**`-on-up` の側も含む。それが発火する release は、mode を閉じるのと同じ edge だから**）、
  `action-drag-scroll-on-up` という綴り、相手のいない `action-drag-scroll-*` の調整値。拒まなければ、
  どれも実行時の固着か静かな no-op になる。衝突の一斉検査は
  `ChordConfigSchema.actionUnionFields() + onUpFields()` から導くので、新しく足した action の key は、検査を
  編集しなくても対象に入る。
- **`parseDragScrollAction` は `parseAction` の中で先頭のままにする。** これは排他の一斉検査なので、戻りうる
  どの分岐よりも前に走らなければ、衝突を報告できない。native action の desugar（`action-spotlight` /
  `-screenshot` / `-mission-control`）よりも前である。その block の後ろにあったとき、`action-drag-scroll` は
  静かに捨てられ、row は普通の打鍵として読み込まれた。
- **gesture ではなく、その境界は文書にある**: [docs/non-goals.md](docs/non-goals.md) §7。chord は、すでに
  受け取っている delta を、即座の作用 1 つに変換してよい。2 つの delta を比べる必要が出た時点で、それは
  wand のものである。

### `[battery]`（chord 3.1.0+ — 左右分割のキーボードの電池の見張り）

表が 1 つで、binding は無い: Imprint の dongle が報告する残量が初めて `threshold` に達したとき、キーボードの
半分ごとに `action-shell` を 1 回実行する。ユーザーに見える形は README にある。以下は、退行させてはならない
こと。

- **wire は canon のもので、こちらのものではない。** report ID `0x21`、usage page `0xFF31`、本体は
  `{source, level}`（canon の `patches/zmk/vkey-report.patch`、`zmk_hid_split_battery_report`。2026-09-24 に
  USB の線の上で実測）。`source` は dongle の peripheral の slot の index で、物理的にどちらの半分かは
  hardware の上で確かめるしかない。だから chord はそれを `CHORD_BATTERY_SOURCE` としてそのまま渡し、左右の
  名前を付けない。`level == 0` は切断された半分を表す: ZMK の central は、peripheral が切断するたびにそれを
  送り（`split/bluetooth/central.c`）、dongle 自身の起動も半分ごとに 1 つ出し、host には普通の report として
  届く。
- **`VKeyHIDSource` は report ID で振り分け、何も判断しない。** `0x20` → v-key の sink、`0x21` → battery の
  sink で、どちらも bytes だけ。sink は `start()` のたびに設定（し直）する。Controller は config を読み込む
  たびに `start()` を呼ぶので、source が v-key のために install された後の reload で足された `[battery]` の
  表も、自分の sink を得る。level はすべて `log.line` に出す（debug の条件は付けない）: 変わるのは 1 時間に
  数回で、level が見える場所は log しかない。
- **判断するのは `BatteryThresholdTracker` である（ChordCore、純粋、test 済み）。** 1 回の放電で、source
  ごとに通知は 1 回: 越えたときに latch し、`threshold + rearmMargin`（5）で初めて re-arm する。`0` と
  `> 100` は測定値ではない。通知もしないし、re-arm もしない。config の読み込みをまたいで引き継ぐ
  （`retuned(to:)`）: file watcher は保存のたびに reload するので、latch は threshold が動かないかぎり
  残る。無関係な編集が、まだ残量の少ない半分を通知し直してはならない。
- **report は変化のときだけ届く。** 半分が知らせるのは level が変わったときだけで、30 s 操作が無いと測定を
  止める（`CONFIG_ZMK_IDLE_TIMEOUT`）。だから、越えたことは次の変化で現れる。使わずに減っていく
  キーボードは、使われるまで黙っている。poll を足さない: host の側には poll する相手が無い。
- **source は、config が v-key または `[battery]` を宣言しているときに arm する**
  （`maybeStartVKeySource`）。だから battery だけの config も、v-key の config とまったく同じように
  Input Monitoring を求められる。
- **`daemon --pause` の対象ではない。** pause は入力の処理を止める。半分の電池が切れかけていることは、
  pause 中でも知る価値がある。
- **chord は何も描かない**（[docs/non-goals.md](docs/non-goals.md) §6）: 通知は `action-shell` の仕事
  （README では `terminal-notifier`）で、`ActionDispatcher.dispatchShell` を通して、いつもの env の上に
  `CHORD_BATTERY_SOURCE` / `CHORD_BATTERY_PERCENT` を重ねて発火する。`@name` は、binding の resolver で
  `[action-aliases]` に対して解決する — resolver は 1 つ、表も 1 つ。
- **parse は全か無かである**（`Config.parseBattery`）: `threshold`（1–100）と `action-shell`（空でない）は
  どちらも必須。欠陥が 1 つでもあれば `battery-invalid`（または既存の型 / alias の kind）になり、表の全体が
  `nil` になる。形の誤り（`[[battery]]`、`battery = 5`）も同じ kind。binding には決して影響しない。
  `[battery]` は `chord.bindings.v4` の文書に入らない（binding だけ）ので、`daemon --reload --dry-run` は
  それを diff しない。`config --show`（text）は表示する。`dropped[]` では、`battery-invalid` だけが
  `section = "[battery]"` を持つ。この表から上がる共用の kind（`unknown-key`、`field-type-mismatch`、
  `undefined-action-alias`）は `"[[bindings]]"` として出る。これは手書きの対応表に前からある穴で、
  `[options]` にも同じ穴がある。message は節の名前を示す。

### 設定

- **repo の root の `config.toml` が、正本の template である**。ユーザーはそれを `curl` で
  `~/.config/chord/config.toml` に置く（[README.md](README.md) の Configuration の節を参照）。
  **app はそれを読むだけ** — 決して書かず、例を自動生成せず、実行時の上書きを保存しない。wand / facet と
  同じ方針: chord が何をするかを知るためにユーザーが見るものは、このファイルだけである。
- **設定の GUI は無い** — 設計による。NSPanel を使う設定画面を提案しない。どの option も、1 つの TOML
  ファイルにある。
- **binding ごとの失敗は致命的ではない**。`input` の parse に失敗した binding や、`action-*` の形が崩れた
  binding は、config の全体を拒まずに、**警告を出して drop する**。typo が、ファイルのほかの場所で動いている
  binding を黙らせることは決してない。明示の検証の経路は `chord config --validate`（`--strict` は、何か
  drop されていれば 1 で終わる）。

### TOML parser

- **TOML の parse は swift-toml-edit の `Toml` module に任せている**（Sill-1 — family で唯一の TOML の
  実装）。[Sources/ChordCore/TOML.swift](Sources/ChordCore/TOML.swift) は薄い shim で、
  `@_exported import Toml` + `public typealias TOML = Toml` だけなので、既存の `TOML.parse` /
  `TOML.Value` の参照は変わらずに解決する。以前の手書きの parser（wand の `parseTOMLSubset` から移植）は、
  chord が swift-toml-edit に移ったとき（sill 0.11.0 のころ）に退役した。
- **inline table は使え**、chord はそれに依存している: `when-vars = { a = 1, b = 2 }`（`[when]` の条件 —
  Config+Condition.swift）と `[[remap]] map = { … }`（Config+Remap.swift）は、どちらも
  `Toml.Value.table` を decode する。新しい `.toml` の書き方の上限は、swift-toml-edit の TOML 1.0 の完全な
  対応で決まり、手元の parser の予算では決まらない。

### Modifier（左右の問題）

- **`Modifiers` は 2 つの層を持つ UInt16 の OptionSet である**: どちらの側でもよい bit
  （`.cmd` / `.opt` / `.ctrl` / `.shift` / `.fn`）は、物理的にどちらの側にも一致する。側を指定する bit
  （`.lcmd` / `.rcmd` / `.lopt` / `.ropt` / `.lctrl` / `.rctrl` / `.lshift` / `.rshift`）は、その側を
  求める。
- **event が持つのは側を指定する bit だけ** で、どちらの側でもよい bit は決して持たない。これは
  `EventTap.readModifiers` が守る契約で、CGEventFlags の raw value から、device に依存する NX_DEVICE\* の
  bit を読む（`IOKit/hidsystem/IOLLEvent.h` によれば lcmd は `0x00000008`、など）。OS が抽象的な mask だけを
  立てたとき（まれ。一部の software keyboard）は、adapter が既定で左を選ぶ。どちらの側でもよい binding は
  発火し、左を厳格に求める binding に誤って一致することはない。
- **照合は述語に基づき**（`Modifiers.matches(event:)`）、`==` ではない。種類ごとに:
  - binding に `.lX` と `.rX` の両方 → 両側が押されている
  - `.lX` だけ → L が押され、R は無い
  - `.rX` だけ → R が押され、L は無い
  - `.X`（どちらでも）だけ → 少なくとも片側が押されている
  - どちらも無い → 両方とも無いこと

  この契約は [Tests/ChordCoreTests/MatcherTests.swift](Tests/ChordCoreTests/MatcherTests.swift) の test が
  固定する。特に `testUltraLLPattern` は、canon の移行の土台である ZMK の ULTRA_LL との一致を表す。
- **合成の key を post するとき**、dispatcher は抽象的な mask（`.maskCommand` など）を立て、device に依存
  する bit は、binding が特定の側を求めたときだけ立てる。素の `action-keys = "cmd - c"` は、device に依存する
  bit を立てずに post するので、受け取る app には「どちらの側でもよい cmd」に見える — ユーザーが書いた
  とおりに。

### Keycode（F13–F24 の問題）

- F1–F20 は、Apple が文書化した `kVK_F1…kVK_F20` の定数を使う。
- F21–F24 には kVK の定数が **無い** — Apple は一度も割り当てていない。
  [Sources/ChordCore/KeyCodes.swift](Sources/ChordCore/KeyCodes.swift) の値は、Karabiner-Elements や
  firmware の remapper が HID usage 0x70–0x73 に対して慣習的に出す、未割り当ての slot である。これが、今日の
  macOS のキーボードが使う事実上の慣習になっている（ZSA Moonlander、自作の QMK の build など）。
- 物理的に F21–F24 が無いキーボードは、それらの binding に届かない。これは正しい動作で、bug ではない。
  逃げ道は `keycode-NN` の形（raw の `CGKeyCode`）で、vendor に固有の media key もこれで bind できる。

### Log

- **logger は sill の `LogKit` である** — chord は自前の logger を持たない。process 全体で使う `log`
  （`Log(app: "chord")`）は [Sources/ChordCore/Logging.swift](Sources/ChordCore/Logging.swift) で宣言し、
  Adapter と App の module が層の規則を破らずに届くようにしている。水準は 2 つ: `log.line`（常に出る）と
  `log.debug`（`CHORD_DEBUG` が設定されている間だけ。あるかどうかが合図で、起動時に 1 回だけ読む。run.sh は
  それを設定し、brew / 素の起動は静かなまま）。
- **どちらも `/tmp/chord.log` に書く**。`CHORD_DEBUG` があれば、どちらも stderr にも写すので、foreground の
  ユーザーは event をその場で見られる。ファイルは `O_APPEND` で開いたままなので、daemon と CLI の client は
  行の単位で混ざり、動いている daemon の下で `rm /tmp/chord.log` をしても、次の行で作り直される。すべての
  app が欲しがる log の変更は、ここではなく sill に入れる。
- **EventTap / dispatch の hot path では `log.debug` を気前よく使う**。無効のときの代償は bool の確認 1 つ
  （message は autoclosure で、組み立てられない）。mouseMoved ごとの log はしない。drag-scroll の motion tap
  は約 96 回/s 発火し、この条件があっても多すぎる。
- **`WatchLog` は chord 自身の channel で、log の水準ではない**
  （[Sources/ChordCore/WatchLog.swift](Sources/ChordCore/WatchLog.swift)）: `daemon --watch` が tail する、
  event ごとの stream。ファイルがあることが購読を表すので、daemon は決してそれを作ってはならない — そして
  作ってしまうのが、まさに LogKit の logger である。`log` に畳み込まない。

### Debug — Claude Code が動いている daemon を観察する方法

chord は **headless** である（`LSUIElement`、Dock の icon なし、window なし）。agent は「画面を見て」動きを
確かめることができない。だから daemon は、terminal だけですべて debug できるように作ってある。

1. **`CHORD_DEBUG=1` を付けて foreground で動かす**。event がその場で流れる:
   `CHORD_DEBUG=1 .build/debug/chord`。これは `log.debug` を有効にし、log の行をすべて `/tmp/chord.log` に
   加えて stderr にも写す。
2. 2 つ目の shell から **log を tail する**: `tail -f /tmp/chord.log`。観察の手段はこれだけで、ほかに見る
   ものは無い。
3. **trace を読む。** 成功した binding は、順に次を log に出す:
   ```
   event-tap: installed (mask=0x…)
   config startup: N bindings loaded, 0 dropped
   dispatch.keys: "screenshot" → mods=12 code=21
   ```
   `dispatch.*` の行が無ければ、matcher が何も見つけなかったということ。`input` の欄の modifier mask と、OS が
   見ているものを照らし直す（`CHORD_DEBUG=1` を使い、その chord を押す）。
4. `chord config --validate` で **config を確かめる**（exit 0 + binding の数、または config.toml が parse
   できないとき exit 1）。`chord config --doctor` の形は、加えて Accessibility の状態と、daemon が今動いて
   いるかどうかを報告する。

**rebuild の後の AX の許可:** `swift build` は binary を ad-hoc で署名し直すので、Accessibility の許可が
外れることがある。症状は、log の `event-tap: tapCreate failed` と、どの binding も発火しないこと。System
Settings で許可し直すか、許可が残るように永続の証明書（`setup-signing-cert.sh`）を使う。起動し直す前に、
`pgrep -lf chord` で何が動いているかを見て、`./stop.sh` で残った instance を片付ける。

### `chord daemon --resign` と、brew の sandbox の署名の落とし穴

- **Homebrew の build の sandbox は、`security` がユーザーの login keychain に触るのを妨げる** — brew の
  source の調査（`Library/Homebrew/sandbox.rb`）と、v0.3.x の install の log で確かめた（証明書がユーザーの
  keychain にあるのに、sign-id が `-` に解決された）。**formula ごとに sandbox を迂回する DSL は無い**
  （`allow_network_access!` が唯一の逃げ道で、network だけのもの）。
- **formula の install は常に ad-hoc で署名する。** formula の中で `setup-signing-cert.sh` を呼ぶ形を再び
  持ち込まない。どのみち ad-hoc に落ちていたうえ、それが静かで紛らわしかっただけである。今の formula は
  意図して `codesign --force --sign -` をし、永続の identity への差し替えには `chord daemon --resign` を
  使うようユーザーに案内する。
- **`chord daemon --resign` がまとめて行う**のは、codesign + service の再起動で、CLI の 1 手で済む。検出の
  順: `/opt/homebrew/Cellar/chord/*/Chord.app` → `/Applications/Chord.app` → `~/Applications/Chord.app`。
  Cellar の entry が複数あれば、版の最も高いものを選ぶ（`sorted(by: >)`）。`brew services` が失敗したら
  `launchctl kickstart` に落ちる。再起動の段が失敗しても、署名のし直しは exit 0 で成功する。肝心な操作は
  署名のし直しだから。
- **app をまたぐ型**: wand / facet も同じ brew の sandbox の落とし穴に当たる。変更を運ぶときは、同じ
  `daemon --resign` の形をそれらの repo に当てる。

### Bundle と署名

- **bundle id は `com.chord.chord` である**（[Info.plist](Info.plist) で設定）。TCC は Accessibility の許可を
  コード署名の identity に結び付けるので、ad-hoc の署名では rebuild のたびに許可を失う。
  [setup-signing-cert.sh](setup-signing-cert.sh) は永続の自己署名の証明書を作り、許可が rebuild を越えて
  残るようにする。[package.sh](package.sh) は `Chord.app` を組み立て、その identity で署名する（`--dev` →
  `Chord-dev.app` / `com.chord.chord.dev` で、TCC の衝突なしに Homebrew の install と共存する）。wand /
  facet と同じ型。
- **`setup-signing-cert.sh` は、key の partition list を** `apple-tool:,apple:,codesign:` **に広げる**。
  password は terminal で尋ね、広げるのは key に `apple:` が無いときだけ。`security import -A` は
  `apple-tool:` のままにするので、`codesign` が締め出される: ssh 越しなら `errSecInternalComponent`、GUI の
  session なら SecurityAgent の dialog が出て、LaunchAgent の rebuild はそこで止まったままになる。使える key
  では、何も出さずに exit 0 で終わる動作を保つ。capsule の `verify.sh` が、chord の profile の verify の
  たびに、無人で、出力を log に入れてこの script を実行し、失敗すると実行が止まるからである。terminal が
  無いとき、list が要る key は、message を出して exit 1 になる。`-l chord-dev` は重要である: 無いと、
  keychain の署名用の key すべてに list が付く。password を間違えると exit 1 で何も変わらない。identity が
  すでにある経路でも確認するのは、このためである。読み返すには、keychain の lock を解いた session で
  `security dump-keychain -a` を使う（lock されたものは `partition_id` の entry を出さない）。
  `security create-keychain` で作った keychain も、設定の有無に関わらずそれを出さず、間違った password を
  exit 0 で受け付けるので、login keychain の代わりにはならない。2026-11-07 に macOS 26 で実測: Tart VM の
  login keychain と、host の上の、その使い捨ての keychain（canon t-35cd）。
- **`LSUIElement = true`** — Dock の icon なし、menubar の item なし。daemon は意図して見えないように
  している。

### CLI の仕様

- **文法**: `chord <domain> --<verb> [--mod]`（yabai 式の domain と verb）。**`config` domain** は設定で、
  単独で動き、daemon は要らない: `config --validate`（`--strict` / `--json`）/ `config --show`
  （`--json` / `--include-dropped`）/ `config --doctor`（`--json`）/ `config --emit-schema` /
  `config --observe`。このうち `config --emit-schema` は、config.toml の INPUT の JSON Schema（Draft-07、
  editor の補完用）を、`ChordConfigSchema` の descriptor から出す。コミットしてある `config.schema.json` は
  `chord config --emit-schema > config.schema.json` で作り直す。**`daemon` domain** は寿命の管理で、
  daemon が動いていないときの制御の verb は `3` で終わる: `daemon --reload`（`--dry-run`）/
  `daemon --quit` / `daemon --pause` / `daemon --resume` / `daemon --toggle` / `daemon --show` /
  `daemon --watch` / `daemon --resign`。**`query` domain**（下）。
  top-level — `chord`（daemon を動かす）/ `[<domain>] --help`（別名 `-h`）/ `--version`（別名 `-V`）。
  詳しい log は環境変数で有効にする（`CHORD_DEBUG=1`、run.sh が設定する）。flag ではないので、brew / 素の
  起動は静かなまま。
- **文法は 1 つの表である: `ChordApp.grammar`**
  （[Sources/ChordApp/Main.swift](Sources/ChordApp/Main.swift)）。sill の `CLIKit.Grammar`。ほかはすべて
  CLIKit がそこから導く — argv の解決のしかた、どの handler が走るか、`--help`（全体と domain ごと）、
  すべての usage error（exit 2。それに答える help で終わる `chord: …` の 1 行）、EXIT CODES の表。規則は
  sill のもので、`Sources/CLIKit/CLIKit.swift` と導入の手引き `docs/clikit.md` に 1 度だけ書いてある:
  1 つの domain に verb は 1 つ。modifier は、それを挙げている verb とだけ使え、決して静かに捨てない。
  2 度渡した flag は error。domain より前の flag には、それを持つ domain の名前を示す。打ち間違えた domain や
  flag には最も近い名前を示す。値は arity のとおりに、そのまま取る。chord が持つのは、
  語彙、要約、値の意味（`--limit` は正の整数でなければならない）、それぞれの handler。
  **flag を足すには、文法に足す** — `main()` の中の `if argv.contains(...)` でも、手書きの help の行でも
  決してない。
- **`exit()` の場所は 1 つだけ: `CLIKit.finish`。** handler は `CLIKit.Outcome`（`.ok(text)` /
  `.fail(code, "chord: …")` / handler がすでに出力したなら `.code(n)`）を返す。`main` は
  `CLIKit.dispatch` を呼び、outcome を `CLIKit.finish` に渡す。`CLIDispatchTests` は、exit せずに argv を
  dispatch する。`runServer` の中の 2 つの `exit()` は意図したもの（daemon の起動時の致命的な経路で、test する
  呼び出し元が無い）。`exit()` を handler に散らさない。
- **Exit code** — family の下限に、chord 自身の code を 1 つ足したもの: `0` 成功 · `1` command が失敗した
  （config.toml が不正か読めない、`--validate --strict` が引っかかった、`--doctor` の判定が失敗した、
  `--observe` / `--watch` / `--resign` が実行できなかった、動いている daemon が `query` に答えなかった） ·
  `2` usage error · `3` daemon が動いていない。`2` と `3` の意味はそれだけで、app の失敗に決して流用しない
  （help は、この 2 つに下限の文言を表示する）。
- **`daemon --pause` / `daemon --resume`** は、`pauseLock` で守られた 1 つの `pausedFlag` を切り替える。
  tap の callback の hot path は、matcher の snapshot を見るよりも前にそれを読む。`daemon --pause` は、
  matcher に触れずに、すべての event に `.passthrough` を返す。だから daemon は AX の許可を持ったままで、
  打鍵の代償は bool の確認 1 つ + mutex の取得 1 つ。chord が入力を食べてはならない、screencast / game /
  Zoom の画面共有のためのもの。
- **`daemon --toggle`** は糖衣である: 動いている daemon の status file を読み、「paused」を探し、逆の command
  を post し、求めた状態を表示する（`chord: paused` / `chord: resumed`）。すべて client の側で実装してあり、
  新しい IPC の経路は無い。status file は、遷移のたびに server が更新するので、
  `chord daemon --toggle` ↔ `chord daemon --toggle` を速く繰り返しても一貫したままである。
- **`config --validate` は既定では寛容で、`--strict` は CI のためのもの**。`--strict` が無ければ、drop は
  致命的ではない（binding 1 つの typo で pipeline は失敗しない）。`--strict` があれば、警告か drop が 1 つでも
  あると `1` で終わる。読めない、または parse できない config.toml は、どちらでも `1` で終わる。要約の行は常に
  `parsed: N bindings, M fallbacks; dropped: K, warnings: W` を表示する — awk / grep 用。機械向けの形は
  `--json`。
- **`config --doctor`** は sill の CLIKit の `DoctorReport`（family で 1 つの配置と `--json` の形）である:
  `✓` / `✗` の判定は Accessibility と Bindings（config.toml が読み込め、drop が無い）、`·` の事実は Input
  Monitoring、config のファイル、daemon。exit 1 になるのは判定が失敗したときだけ — Input Monitoring が要る
  のは v-key / `[battery]` だけで、config が無いのは有効な空の daemon で、doctor は daemon が動いていると
  期待しない場所で走る。daemon の行は sill の DaemonKit の `doctorCheck()`: 生死は lock（下）で決まり、
  status file（daemon より長く残る）でも query の socket でもない。読めない lock file は、報告を失敗に
  する。
- **生死は推測ではなく lock で決まる**（sill の `DaemonKit`、sill の `docs/daemon-link.md`）。`runServer` は、
  何よりも先に `/tmp/chord.lock` を取る（`flock`。process がどう終わるにせよ、終わるまで持つ）。2 つ目の
  daemon は、exit 1 と、持ち主の pid を添えて断られる。daemon が要る client の verb はすべて、まず lock に問う
  （`requireRunning`）: 持ち主がいなければ、status file や query の socket が何と言おうと、family の message を
  出して exit 3。lock を取るのは `runServer` で、決して `Controller.start()` ではない: test suite は Controller
  を process の中で start するので、そこで取ると CLI の test が daemon を見てしまう。
- **制御の verb（`daemon --reload` / `--quit` / `--pause` / `--resume` / `--toggle`）は、Distributed
  Notification Center で動いている daemon と話す**。経路は `ChordApp.link`（sill の DaemonKit。
  [Sources/ChordApp/Control.swift](Sources/ChordApp/Control.swift) を参照）: 通知の名前は
  `com.chord.app.control`（凍結）で、object は `ControlCommand` — verb の語幹（`reload`）。perch / wand /
  facet と同じ wire。**制御のために**（書き込みだけの verb）別の IPC を発明しない。post は撃ちっぱなしで
  ある: 成功は、出力なしの exit 0 で、daemon が動くのを待つものは無い。daemon が動いていなければ `3` で
  終わる。chord 4.x は command を通知の名前として post し（`chord.reload`）、status file の mtime を ack と
  みなした。chord 5.0.0 はその両方をやめたので、4.x の daemon に 5.x の CLI の声は届かない。
- **`daemon --show` は逆向きの一方通行である**: DNC は返事ができないので、daemon が start / reload / binding の
  発火のたびに小さな status file（`/tmp/chord.status`）を書き直し、`daemon --show` はそれを読むだけ。読むのは
  daemon が lock を持っている間だけで、ファイルが daemon より長く残るためである（daemon がいなければ exit 3）。
  **そのスカラーの status の 1 行には**、ファイルで足りる。pause の状態を読むだけのために request/response に
  手を伸ばさない。
- **`chord query --…` は読み取り専用の request/response の経路である** — 「IPC を発明しない」に対する意図した
  例外で、スカラーの status file が運べない、構造を持つ実行時の状態のためのもの: 生きた状態変数の値（名前が
  key）、読み込んだ binding の数、最近の発火の履歴。AF_UNIX の socket（`/tmp/chord-query.sock`、
  [QuerySchema](Sources/ChordCore/QuerySchema.swift)、wire の版は `chord.query.v1`）で、daemon は serial
  queue の上で listen し（[QueryServer.swift](Sources/ChordApp/QueryServer.swift)）、JSON の文書 1 つで答え、
  tap の hot path には決して触れない。`query` の verb はまず lock に問う（daemon がいなければ exit 3）。動いて
  いる daemon が socket で答えなければ exit 1。3 つの IPC の形は、向き + 中身で分かれていて、そのままに
  しなければならない: **制御**（reload / quit / pause）は書き込みだけの DNC、**スカラーの status の 1 行** は
  status file、**構造を持つ読み取り** は query の socket。まとめない。4 つ目も足さない。
- **config の自動 reload**: [ChordConfig.path](Sources/ChordCore/Models.swift) に対する sill の
  `FileWatcher`（product は `FileWatch`）で、Controller が所有する（`installConfigWatcher`）。inode ではなく
  path を追う: その場での書き込み、atomic な保存、削除、作り直しは、どれも、連続した変化が 150 ms 静かに
  なった後の `controller.reload()` 1 回で終わる（後縁だけ — 前縁だと、その場での保存を書きかけのまま読んで
  しまう）。config が無いとき、または `~/.config/chord/` が無いときは、何も作らずに待つ。状態の遷移は
  `config-watch: …` として `/tmp/chord.log` に出る。起動時の読み込みより前に arm するので、その間の保存も
  失われない。`daemon --reload` は、同じ経路を手で起こすもの。

## 慣習

- **commit メッセージ**: gitmoji が主導する — `<:gitmoji:>[(<scope>)][!] <subject>`。先頭の `:code:` が
  type である（Conventional の `<type>` の語は退役した。古い `<type>(scope):` の token は lint が受け付けて
  無視するので、古い履歴も通る）。機械の正本は `glyph rules`。手元の hook を clone ごとに 1 回入れる:
  `glyph hook install`。
- **README は英語だけ**（[README.md](README.md)）。fleet の
  [doc-consistency-policy](https://github.com/akira-toriyama/.github/blob/main/docs/doc-consistency-policy.md)
  に従う。ユーザーに見える振る舞いが変わったら更新する。
- source を編集したら、turn を終える前に **`swift build` が通ること**。
- **明示の OK なしに push しない**。facet / wand から受け継いだ、品質優先の段階的な作業の進め方。手元の
  commit は自由にしてよい。push / merge は maintainer の合図を待つ。

### config.toml の文法の追加

機能の PR が `config.toml` に新しい節 / 欄を足すとき:

- **破壊的変更はしてよい**。config の文法は、版の付いた `chord.bindings.v*` の schema の一部で、形を変える
  手段が major bump である。bump を避けるためだけに、悪い形を deprecation の別名で取り繕わない。新しい形が
  正しいなら、それを出して schema を bump する。（これまでの改名: v0.5 の 1 つの `[aliases]` → v0.6 で
  `[action-aliases]` / `[input-aliases]` に分割。）
- **書き方の好み（want / better であって、must ではない）**: **共用の欄をくくり出す** 形より、
  **それだけで完結した節** の形を選ぶ。N 個の entry の上に欄を 1 つか 2 つだけくくり出すのは、たいてい、構文が
  分かれる代償に見合わない。どの entry も実質の代償なしに共用の欄を持てるなら、それがよりきれいな形である:

  ```toml
  # preferred (self-contained)
  [[bindings]]
  input = "rctrl + ralt + rshift - c"
  apps = ["com.google.Chrome"]
  action-keys = "ctrl + shift - tab"

  [[bindings]]
  input = "rctrl + ralt + rshift - c"
  apps = ["com.microsoft.VSCode"]
  action-keys = "cmd + shift - ["
  ```

  ```toml
  # disliked (hoisted shared `input`)
  [[bindings]]
  input = "rctrl + ralt + rshift - c"

    [[bindings.per-app]]
    bundle-id = "com.google.Chrome"
    action-keys = "ctrl + shift - tab"

    [[bindings.per-app]]
    bundle-id = "com.microsoft.VSCode"
    action-keys = "cmd + shift - ["
  ```

- **共用の欄をくくり出す形も、元が取れるならよい**。省ける手間が大きいので、好まない形を今も残している例:
  - `[[remap]] modifiers = "..."; map = { … }` は、N 個の binding（10 個以上になりうる）を 1 つの row に
    畳む — 効果が大きい。
  - `[[sequence]] prefix = "..."; timeout-ms = N; [[sequence.bindings]] …` は、1 つの prefix + N 個の子の、
    状態変数の binding の仕組みに desugar される。手で全部書くと行数は 3 倍になる。
  - `[[bindings.per-app]]` は微妙なもの — 省けるのは binding ごとに `input` の 1 行だけ。廃止か維持かの判断は
    issue #64 で追っている。新しい機能の PR は、先にその issue を見直さずに per-app の形を広げない。
    **`action-*` を 1 つでも宣言した per-app の entry は、元の row の action を置き換える**（down の側と
    on-up の側は、それぞれ独立に）。key ごとに重ねるのではない。merge していたときは、別の *kind* の action
    への上書きが表現できなかった。合成した row が両方を持ち、`action-drag-scroll` の「1 回の押下に所有者は
    1 つ」の一斉検査が、元の row の key のせいにしながらそれを drop した。また、entry の `action-keys` の下で
    元の `action-shell` が静かに二重に発火した。

- **3 つ目の書き方を発明しない**。今あるのは、既存の 2 つの形（それだけで完結した `[[bindings]]` と、上の
  3 つのくくり出しの糖衣）である。たとえば、すべての節が受け継ぐ top-level の `default-modifiers = "ctrl"` を
  足すのは、新しい 3 つ目の書き方になる。既存の形のどれかに従う新しい糖衣を足すほうを選ぶ。

### CLI の option の追加

上の `config.toml` の方針の写しで、`chord <domain> --<verb> --…` に足す flag に **同じ 2 つの規則** を当てる:

- **破壊的変更はしてよい**。CLI はユーザーとの契約の一部だが、schema で版を付けた wire の契約ではない。改名は
  `--help` に見え、README の CLI の表 / glossary §7 も揃えて保つ。新しい綴りが正しいなら、改名を避けるため
  だけに長く残る別名（`--old-name` → `--new-name`）を足さない。前例: PR #63 は、
  `chord daemon --quit --json` を静かに受け付けて捨てる振る舞いを、2 つの release にまたがって警告してから
  消すのではなく、そのまま消した。
- **書き方の好み（want / better であって、must ではない）**: それぞれの verb の modifier は
  **それだけで完結** させる。modifier の flag は 1 つの verb に属し、文法の中でその verb が挙げる
  （`ChordApp.grammar`、[Sources/ChordApp/Main.swift](Sources/ChordApp/Main.swift)）。避けるもの:
  - **global な modifier flag の溜まり場**（#63 より前の設計。`--strict` / `--json` / `--dry-run` が、verb に
    関わらず静かに受け付けられる 1 つの集合に入っていた）。これは `config.toml` の「共用の欄をくくり出す」形の
    CLI 版で、欠点も同じ: flag がどこで効くかが、呼び出す場所から見えない。
  - **verb によって意味の違う別名**。`--filter` が `config --show` では「regex」、`config --validate` では
    「glob」を意味するなら、それは 3 つ目の書き方の発明の CLI 版である。
- **N 個の verb が本当に意味を共有するなら、綴りを共有してよい**。`--json` は、`config --validate` /
  `config --show`（と `config --doctor`）を通して、正当に「機械が読める文書」を意味する。文法の中でそれぞれの
  verb に挙げるのが、共有した意味を文書にする形であり、平らにすべき boilerplate ではない。
- **3 つ目の書き方を発明しない**。今ある形は次だけ:
  - `chord <DOMAIN> --VERB`（action を選ぶ、素の verb）
  - `chord <DOMAIN> --VERB --MODIFIER`（その verb が文法で挙げる modifier）
  - `chord <DOMAIN> --VERB --MODIFIER VALUE`。値は空白で区切り、modifier の CLIKit の arity `.takes("N")`
    として宣言する。最初に使ったのは `query --recent-fires --limit N`。値はそのまま取るので、`-` で始まる
    引数は flag ではなく値になる — D0 の危険。ほかの modifier はすべて素の boolean。

  たとえば `chord <DOMAIN> --MODIFIER=value`（`=` でつないだ値）、短い flag のまとめ書き（`-s -j` を `-sj`）、
  位置引数を足すのは、新しい書き方になる。持ち込む前に相談する。

## 参考資料

chord の API / architecture の決定のもとになった外部の資料。小節は
**広い → 狭い / 言語に中立 → 言語に固有** の順に並べ、facet の *external-reference-selection* の慣習に合わせる。
どの項目も `(reviewed YYYY-MM-DD)` を持ち、鮮度が一目で分かる。6 か月以上空いたら確かめ直し、確かめられたら
日付を更新する。

### Architecture

- [facet の CLAUDE.md → References → Architecture](https://github.com/akira-toriyama/facet/blob/main/CLAUDE.md)
  *(reviewed 2026-05-24)* を参照 — 同じ hexagonal / Clean Architecture / DDD の文献がここにも当てはまる。
  ここに並べ直さない。
- [wand の CLAUDE.md → References → Architecture](https://github.com/akira-toriyama/wand/blob/main/CLAUDE.md)
  *(reviewed 2026-05-24)* を参照 — chord は、wand の 3 層の Core/AdapterMacOS/AdapterTest の分割をそのまま
  借りている。差分は、あちらではなくここに書く。

### macOS / Apple

- [Quartz Event Services (CGEventTap)](https://developer.apple.com/documentation/coregraphics/quartz_event_services)
  *(reviewed 2026-05-24)* — どの binding もここを通る API。位置は `.cgSessionEventTap`、option は
  `.defaultTap`、`eventMask` は
  `keyDown | keyUp | flagsChanged | leftMouseDown | leftMouseUp | rightMouseDown | rightMouseUp | otherMouseDown | otherMouseUp | scrollWheel`
  （up の変種は、v2 の down/up の対の consume を支える）。mask、tap の位置、user-data の目印の方式を変える
  ときに見る。
- [Carbon Events.h — Virtual Keycodes](https://developer.apple.com/documentation/coreservices/carbon_core/1564550-virtual_keycodes)
  *(reviewed 2026-05-24)* — `kVK_F1…kVK_F20` の権威ある出典。Apple は `kVK_F21…kVK_F24` を定義していない。
  chord はそれらに、Karabiner が慣習的に出す slot を使う（[KeyCodes.swift](Sources/ChordCore/KeyCodes.swift)
  を参照）。F21–F24 を実際に送るキーボードで test せずに、それらの数を「訂正」しない。
- [HID Usage Tables 1.4 — Keyboard page](https://usb.org/sites/default/files/hut1_4.pdf)
  *(reviewed 2026-05-24)* — HID usage 0x70–0x73（F21–F24）の上流の定義。firmware の水準の remapper（QMK /
  VIA / Karabiner）がこれらの key を出すときに送るもの。chord の keycode の対応は、その macOS 側の翻訳である。
- [Hardened Runtime / Code Signing](https://developer.apple.com/documentation/security/hardened_runtime)
  *(reviewed 2026-05-24)* — wand / facet が文書にしている、TCC の Accessibility の許可の懸念と同じ。自己署名の
  永続の identity が、rebuild をまたいで許可を安定させる。
- [AXIsProcessTrustedWithOptions](https://developer.apple.com/documentation/applicationservices/1459186-axisprocesstrustedwithoptions)
  *(reviewed 2026-05-24)* — Permissions.swift が包む、許可の確認 + prompt。`kAXTrustedCheckOptionPrompt` は
  Swift の `var` として公開されている（だから Swift 6 の strict concurrency は、その capture を拒む）。chord は
  文字列 literal の `"AXTrustedCheckOptionPrompt"` を使う — facet と同じ回避策。
- [Distributed Notification Center](https://developer.apple.com/documentation/foundation/distributednotificationcenter)
  *(reviewed 2026-05-24)* — chord が **制御**（`daemon --reload` / `daemon --quit`）に使う IPC で、sill の
  DaemonKit の `post` / `observe` を通す。撃ちっぱなしで、`/tmp/chord.status` の status file がスカラーの
  逆向きの経路になる。facet / wand と同じ型。**制御のために** 別の request/response の IPC を発明しない。
  読み取り専用の、構造を持つ状態は、文書にした例外である — `chord query` の AF_UNIX の socket
  （[QuerySchema](Sources/ChordCore/QuerySchema.swift)、`chord.query.v1`）。3 つの形の分け方は、上の §IPC の
  注記を参照。

### 先行事例

- [Hammerspoon](https://www.hammerspoon.org/)
  *(reviewed 2026-05-24)* — macOS で、Lua で script を書く CGEventTap の働き者。chord の `.cghidEventTap` での
  post + `.eventSourceUserData` による目印は、`hs.eventtap`（合成の event の再入の問題について、実際に使い
  込まれた先行事例）に倣っている。Apple の文書が答えない、hot path の event の順序の問いが出たときに見る。
- [Karabiner-Elements](https://karabiner-elements.pqrs.org/)
  *(reviewed 2026-05-24)* — macOS の事実上の標準の HID remapper。chord の F21–F24 の keycode の数は、Karabiner
  が HID usage 0x70–0x73 に対して出す slot である。`hyper` という modifier の糖衣の名前は、Karabiner の人気の
  ある `Hyper` の rule から取った。普通の key の、HID の水準の一般的な *remap* を chord の中に入れない — それは
  Karabiner の仕事である。（v-key の経路は、意図して狭くした例外: canon の dongle から、自分で定義した vendor
  report 1 つ — usage page 0xFF31 — を IOHIDManager で *読む* だけで、普通のキーボードの HID を横取りも remap も
  決してしない。docs/non-goals.md の §USP / §2 を参照。）

### 形式と慣習

- [TOML 1.0.0 spec](https://toml.io/en/v1.0.0)
  *(reviewed 2026-05-24)* — chord の config が実装する文法。TOML の parse は swift-toml-edit の `Toml` module
  （TOML 1.0 の全体）に任せ、`Sources/ChordCore/TOML.swift` は薄い shim である。inline table は使え、chord は
  それに依存している（`when-vars = { a = 1, b = 2 }`、`[[remap]] map = { … }`）。以前の、手書きの subset の
  parser は退役した。新しい `.toml` の書き方の上限は、swift-toml-edit の対応で決まり、手元の parser の予算では
  決まらない。
- [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/)
  *(reviewed 2026-07-20)* — **退役した祖先** で、由来のためだけに残している。その
  `<type>(<scope>)<!>: <subject>` の文法は、もう書くものではない: 今は先頭の `:code:` が type である（「慣習」を
  参照）。glyph の lint は古い `<type>(scope):` の token を受け付けて無視するので、古い履歴は通り続ける — これは
  過去への寛容であって、2 つ目の合法な形ではない。
- [Gitmoji](https://gitmoji.dev/)
  *(reviewed 2026-07-20)* — 先頭の `:code:` を取り出す語彙。どの code が何を意味し、どの bump を運ぶかは
  `glyph rules`（表は `--md`）にある — 機械の正本。ここに並べ直さず、code を退役した `feat` / `fix` の語に
  対応させ直さない。文章の規則は、account 全体の
  [CONTRIBUTING.md](https://github.com/akira-toriyama/.github/blob/main/CONTRIBUTING.md) にあり、CI が
  `commit-lint.yml` でそれを守らせる。

### CLI の設計

- [Command Line Interface Guidelines (clig.dev)](https://clig.dev/)
  *(reviewed 2026-05-24)* — Unix の哲学の現代の言い直しに、今の慣習を加えたもの。chord の exit code の分け方
  （0 / 1 / 2 / 3）、失敗は stderr / data は stdout、「未知の flag は大きな声で知らせ、決して静かに fallback
  しない」という立場は、直接ここから来ている。
- [POSIX Utility Conventions](https://pubs.opengroup.org/onlinepubs/9699919799/basedefs/V1_chap12.html)
  *(reviewed 2026-05-24)* — `--long-option=VALUE` の構文と、chord が受け継ぐ exit status の意味の、正本の仕様。

### GitHub

- [GitHub Docs](https://docs.github.com)
  *(reviewed 2026-05-24)* — この repo が実際に触る部分の第一の資料: `gh` CLI、Actions の workflow の構文、
  release の draft、branch protection、fine-grained PAT の scope（退役した `HOMEBREW_TAP_TOKEN` の裏で繰り返し
  つまずいた点。その後 `HOMEBREW_TAP_DEPLOY_KEY` の deploy key に置き換えた）。

### 開発環境（Claude Code）

- [Claude Code docs (ja)](https://code.claude.com/docs/ja/overview)
  *(reviewed 2026-05-24)* — chord を作っている agent / toolchain の入口。すぐに関わる下位のページ:
  `/docs/ja/memory`（CLAUDE.md + auto-memory の意味。このファイルの規則の読み込まれ方を決める）、
  `/docs/ja/skills`（`grill-me` のような custom skill。`~/.claude/skills/` の下に入れる）、
  `/docs/ja/settings`（project ごと / ユーザーごとの `settings.json`）、
  `/docs/ja/hooks`（作業の自動化の起点 — `glyph hook install` が書く、手元の git の `commit-msg` hook とは
  別物）。

### Packaging と release

- [Homebrew](https://brew.sh/ja/)
  *(reviewed 2026-05-24)* — 安定した release が出た後の、chord の配布の予定の経路。型は wand / facet と同じ:
  `brew install akira-toriyama/tap/chord` で、`.github/workflows/update-tap.yml` が、release を公開するたびに
  formula の bump を自動で行う。

## 共用 library（atelier）

chord は、swift の app の family の共用 library に乗る（計画:
[atelier](https://github.com/akira-toriyama/atelier)）。共用 library が持つ責務は、
**library の側で広げ、決して実装し直さない**（北極星: 「facet の theme を真似る」と二度と言わない）。module →
target の正確な配線は、[Package.swift](Package.swift) が事実である。

- **[sill](https://github.com/akira-toriyama/sill)** — 共用の theming / CLI の土台。設計 →
  [`docs/DESIGN.md`](https://github.com/akira-toriyama/sill/blob/main/docs/DESIGN.md)。chord は headless なので
  theming は使わず、純粋な atom だけを使う: `CLIKit`（CLI の文法）、`ConfigSchema`（descriptor の型 +
  `config --emit-schema` の裏の Draft-07 への lowering）、`LogKit`（process の logger）、`FileWatch`（config の
  自動 reload の watcher）、`DaemonKit`（daemon とその CLI をつなぐもの: lock、制御の post、status file）。
  [Package.swift](Package.swift) が宣言するのはこの 5 つの product で、`Sources/` の `import` が名指す sill の
  module もこれだけである。sill の theming の major がここをただで通り過ぎるのは、このためである。
- **[swift-toml-edit](https://github.com/akira-toriyama/swift-toml-edit)** — family で唯一の TOML の実装
  （`Toml` module。Swift の toml_edit）。chord は config.toml の parse に使う。

**自分だけで閉じない — 共用の候補は sill の PR を探る**: app の側で実装する前に、「これは 2 つ以上の app で重複する
ことにならないか」と問う。なるなら、sill への PR を考える（共用のしすぎもしない。負債ゼロ ≠ 何でも共用）。

## 複数の session にまたがる作業の方針

task の管理と、session をまたぐ進め方（進み具合の正本 = task の本文だけ、終わっていないことを暗黙のままにしない、
中断のしかた）の正本は [projects/CLAUDE.md](https://github.com/akira-toriyama/projects/blob/main/CLAUDE.md) で、
ここに写しは置かない。破壊的変更と品質優先の扱いも、既存の方針に従う: 破壊的変更 → §config.toml の文法の追加 と
§CLI の option の追加（「破壊的変更はしてよい」）。品質優先 → §慣習（「品質優先の段階的な作業の進め方」、
「明示の OK なしに push しない」）。

## ロードマップの board と task の管理

chord の task は、private な repo
[`akira-toriyama/projects`](https://github.com/akira-toriyama/projects) の furrow の board にある。運用の規則は、
その [CLAUDE.md](https://github.com/akira-toriyama/projects/blob/main/CLAUDE.md) にある。
