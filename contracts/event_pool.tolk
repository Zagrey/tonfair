tolk 1.2

// ============================================================
// event_pool.tolk — контракт EventPool (Tolk 1.2)
// Optimistic Oracle version
//
// Жизненный цикл:
//   1. Деплой (exchange отправляет 0.1 TON + stateInit)
//   2. Добавление сделок: vault'ы пополняют через DepositForDeal (0x105)
//   3. DealFunded (0x110) → exchange при полном финансировании
//   4. Exchange предлагает результат: ProposeResult (0x600)
//   5. Окно до расчёта (getSettleDelay): участник может вызвать Challenge (0x601) + DISPUTE_DEPOSIT
//      Пользовательские события (UGE) сюда не попадают — они торгуются через amm_pool.tolk.
//   6. Super Oracle выносит решение: OracleResolve (0x602), или истекает окно
//   7. Любой вызывает Settle (0x700): распределяет по результату
// ============================================================

// --- КОНСТАНТЫ ---

const DEPLOY_THRESHOLD: int = ton("0.5");
const DEPLOY_FEE: int = ton("0.02");
const TRANSFER_GAS_FEE: int = ton("0.02");
// Комиссия явного возврата одного отклонённого входящего депозита.
// Она удерживается из денег участника: EventPool не субсидирует malformed/late сообщения.
const REJECT_REFUND_GAS_FEE: int = ton("0.01");
const EXPIRE_CALL_GAS: int = ton("0.01"); // caller, а не EventPool, оплачивает ExpireDeal execution
const DEPOSIT_TOLERANCE: int = ton("0.001");
const MAX_DEADLINE_AHEAD: int = 180; // hard cap: deadline не дальше 3 минут от первого депозита
const CHALLENGE_PERIOD_DEFAULT: int = 21600; // 6 часов (SPORT, PREDICTION)
const CHALLENGE_PERIOD_UPDOWN: int = 300;   // 5 минут (UP_DOWN, type 101–105)
const DISPUTE_EMERGENCY: int = 259200;      // 3 суток: спор без вердикта; нет результата у спорта и UP_DOWN
const RESULT_EMERGENCY_PREDICTION: int = 2592000; // 30 суток: нет результата у прогноза (PREDICTION=100)
const DISPUTE_DEPOSIT: int = ton("0.1");     // 10 TON залог challenger'а, // todo 0.1 - временно для дебага

// --- КАСКАД МЕЖДУ ПУЛАМИ ---
// У события/маркета может быть несколько пулов, и resultState живёт в каждом
// отдельно. Чтобы спор и вердикт оракула не зависели от доброй воли биржи,
// пулы обмениваются сообщениями напрямую, аутентифицируя друг друга через
// деривацию адреса (адрес в TON — хеш кода и данных, подделать нельзя).
//
// Верхняя граница индекса: ограничивает и число исходящих сообщений
// (лимит WalletV5/TVM — 255 на транзакцию), и газ на деривацию адресов.
// 64 пула при пороге 15 000 сделок — это ~960 000 сделок на одно событие.
const MAX_POOL_INDEX: int = 63;
// Стоимость одного сообщения каскада: forward fee + газ получателя на
// деривацию адреса отправителя и запись стораджа. Запас ~4x к фактической
// стоимости (деривация — построение ячейки и хеш, ~3000 gas).
//
// Кто платит:
//   - вердикт (0x603) и анонс (0x606) — инициатор, ассертом на attached value;
//   - заморозка (0x604) — из самого DISPUTE_DEPOSIT, который только что пришёл.
//     Иначе пришлось бы менять vault.tolk (он пересылает ровно DISPUTE_DEPOSIT),
//     а это сменило бы code hash Vault и, значит, адреса ВСЕХ существующих
//     кошельков пользователей. Отсюда инвариант, проверяемый в ветке 0x601:
//     DISPUTE_DEPOSIT >= FANOUT_MSG_COST * maxPoolId.
const FANOUT_MSG_COST: int = ton("0.005");

// ResultState (uint2)
const RS_PENDING: int = 0;    // результат не предложен
const RS_PROPOSED: int = 1;   // биржа предложила; идёт окно оспаривания
const RS_DISPUTED: int = 2;   // оспорено; ждём Super Oracle
const RS_RESOLVED: int = 3;   // Oracle выставил окончательный результат

// Состояние финансирования отдельной сделки (uint4).
const DS_FUNDING: int = 0;
const DS_FUNDED: int = 1;
const DS_EXPIRED: int = 2;

// Причины DealExpired (uint8), отправляемые scanner'у для аудита.
const EXPIRE_TIMEOUT: int = 1;
const EXPIRE_DEADLINE_MISMATCH: int = 2;
const EXPIRE_INVALID_DEADLINE: int = 3;
const EXPIRE_PARAMETERS_MISMATCH: int = 4;
const EXPIRE_INVALID_AMOUNT: int = 5;
const EXPIRE_NO_DEPOSITS: int = 6;

// --- КОДЫ ОШИБОК ---

const ERR_EXCHANGE_ONLY: int = 101;
const ERR_INVALID_DEAL_ID: int = 102;
const ERR_DEAL_NOT_FOUND: int = 104;
const ERR_NOT_PARTICIPANT: int = 107;
const ERR_DEALS_COUNT_ZERO: int = 108;
const ERR_EXCHANGE_ONLY_DEACTIVATE: int = 109;
const ERR_RESULT_NOT_SET: int = 110;
const ERR_NOT_SETTLEABLE: int = 112;
const ERR_WRONG_STATE: int = 113;
const ERR_ALREADY_DISPUTED: int = 114;
const ERR_DISPUTE_DEPOSIT_WRONG: int = 115;
const ERR_ORACLE_ONLY: int = 116;
const ERR_CHALLENGE_PERIOD_OVER: int = 117;
const ERR_INVALID_CONFIG: int = 118;
const ERR_INVALID_BET_TYPE: int = 119;
const ERR_EXPIRE_TOO_EARLY: int = 120;
const ERR_DEAL_ALREADY_FUNDED: int = 121;
const ERR_EXPIRE_GAS_TOO_LOW: int = 122;
const ERR_NOT_SIBLING_POOL: int = 123;
const ERR_FANOUT_VALUE_TOO_LOW: int = 124;
const ERR_POOL_INDEX_TOO_BIG: int = 125;

// --- СТРУКТУРЫ ДАННЫХ ---

// Суммы одной сделки вынесены в ref-ячейку: 4 coins-поля суммарно до ~500 бит,
// что не даёт им переполнить root-ячейку DealData (267+267+4+64 = 602 бит без ref).
struct DealAmounts {
    amountBuy: coins     // требуемый депозит покупателя
    amountSell: coins    // требуемый депозит продавца
    depositedBuy: coins  // фактически внесено покупателем
    depositedSell: coins // фактически внесено продавцом
}

struct CreatorData {
    creatorWallet: address
    creatorFeePct: uint3
    exchangeFeePct: uint3
}

// Данные одной сделки. betType/betParam хранятся здесь для on-chain определения победителя.
// Root-ячейка: 267+267+4+64+3+3+1ref = 608 бит — гарантированно вмещается без suppress.
struct DealData {
    state: uint4        // DS_FUNDING / DS_FUNDED / DS_EXPIRED
    fundingDeadline: uint32 // единый deadline, выставленный exchange для обоих Vault
    buyVault: address
    sellVault: address
    betType: uint4      // тип ставки (0–8), см. isWinForBuy
    betParam: uint64    // параметр ставки (кодировка по типу / market id для prediction)
    feeBuyPct: uint3    // комиссия покупателя (0–5%)
    feeSellPct: uint3   // комиссия продавца (0–5%)
    amounts: cell       // ref → DealAmounts
}

struct Actors {
    exchangeWallet: address
    challengerVault: address
    oracleWallet: address
    creatorRef: cell    // ref → CreatorData
}

fun loadCreatorData(actors: Actors): CreatorData {
    return CreatorData.fromCell(actors.creatorRef);
}

// Сколько секунд после последнего изменения результата Settle ещё запрещён.
// UP_DOWN (101–105): 5 мин — результат объективен (цена закрытия свечи).
// Прочие (SPORT=0, PREDICTION=100, ...): 6 ч на Challenge.
// Маппинг зафиксирован в коде контракта — другое значение технически невозможно.
fun getSettleDelay(storage: Storage, actors: Actors): int {
    val eventType = storage.eventType as int;
    return (eventType >= 101 && eventType <= 105) ? CHALLENGE_PERIOD_UPDOWN : CHALLENGE_PERIOD_DEFAULT;
}

// Через сколько секунд после startTime без предложенного результата Settle делает refund.
// PREDICTION (100): startTime = конец приёма ставок по маркету, официальный результат
// (выборы, назначения) может прийти через недели — 30 суток.
// Прочие (SPORT=0, UP_DOWN=101–105): результат известен в течение часов — 3 суток.
fun getResultEmergencyDelay(storage: Storage): int {
    return (storage.eventType as int == 100) ? RESULT_EMERGENCY_PREDICTION : DISPUTE_EMERGENCY;
}

// EventPool — только для событий биржи. Пользовательские события торгуются через
// amm_pool.tolk, поэтому «создатель» здесь всегда сама биржа и доли создателя нет.
// Поле CreatorData осталось в stateInit ради неизменной раскладки и геттеров.
fun validateCreatorData(actors: Actors, creatorData: CreatorData) {
    assert(creatorData.creatorWallet == actors.exchangeWallet) throw ERR_INVALID_CONFIG;
    assert(creatorData.creatorFeePct == 0) throw ERR_INVALID_CONFIG;
    assert(creatorData.exchangeFeePct <= 5) throw ERR_INVALID_CONFIG;
}

// --- СООБЩЕНИЯ ---

struct (0x00000105) MsgDepositForDeal {
    dealId: uint64
    fundingDeadline: uint32
    amountBuy: coins
    amountSell: coins
    buyVault: address
    sellVault: address
    betType: uint4
    betParam: uint64
    feeBuyPct: uint3
    feeSellPct: uint3
}

// 0x300: отменить не успевшую профинансироваться сделку после deadline.
// Для отсутствующей сделки exchange передаёт исходный deadline и создаёт tombstone.
struct (0x00000300) MsgExpireDeal {
    dealId: uint64
    fundingDeadline: uint32
}

// 0x600: Предложить результат. Только exchange. PENDING или PROPOSED (до Challenge).
// scoreHome=-1 AND scoreAway=-1 = void (отмена события).
struct (0x00000600) MsgProposeResult {
    scoreHome: int16
    scoreAway: int16
    predictionResult: uint2
}

// 0x601: Оспорить результат. Участник сделки (buyVault или sellVault).
// Только в PROPOSED + в пределах окна. Attached value == DISPUTE_DEPOSIT (10 TON).
struct (0x00000601) MsgChallenge {
    dealId: uint64
}

// 0x602: Финальный результат от Super Oracle. Только oracle address. Только DISPUTED.
struct (0x00000602) MsgOracleResolve {
    scoreHome: int16
    scoreAway: int16
    predictionResult: uint2
}

// 0x603: Вердикт оракула, пересланный соседним пулом того же события/маркета.
// Отправитель аутентифицируется деривацией адреса по fromPoolIndex.
// (Опкод 0x603 использует также Vault для уведомления exchange о стороннем
// депозите — это другое направление и другой namespace, пересечений нет.)
struct (0x00000603) MsgAdoptVerdict {
    fromPoolIndex: uint16
    scoreHome: int16
    scoreAway: int16
    predictionResult: uint2
}

// 0x604: Заморозка на время спора, инициированная соседним пулом.
// Не несёт результата: Challenge — это «зовите оракула», а не заявление счёта.
struct (0x00000604) MsgFreezeForDispute {
    fromPoolIndex: uint16
}

// 0x606: Анонс нового пула соседям снизу (0..fromPoolIndex-1).
// Единственный способ узнать maxPoolId, не доверяя бирже.
struct (0x00000606) MsgPoolBorn {
    fromPoolIndex: uint16
}

// 0x700: Урегулировать сделку. Permissionless. Логика зависит от resultState и времени.
struct (0x00000700) MsgSettle {
    dealId: uint64
}

// 0x500: Вывести комиссии на exchange и уничтожить контракт.
struct (0x00000500) MsgWithdrawFees {}

// 0xdeadbeef: Экстренная деактивация.
struct (0xdeadbeef) MsgDeactivateAndWithdraw {}

// --- ХРАНИЛИЩЕ ---
// actors хранится в reference cell, чтобы освободить место под market/predictionResult/int16 scores.
struct Storage {
    startTime: uint32
    eventId: uint64
    market: uint64
    // Индекс пула среди контрактов одного события/маркета. Входит в stateInit,
    // то есть определяет адрес: это единственный способ иметь несколько
    // контрактов на одну пару. Нужен потому, что состояние аккаунта TON
    // ограничено 65536 ячейками, и один контракт физически не вмещает
    // больше ~21 800 сделок. Он же служит ключом каскада: по нему пул деривит
    // адреса соседей и аутентифицирует входящие 0x603/0x604/0x606.
    poolIndex: uint16
    // Наибольший известный индекс пула этой пары. НЕ входит в адрес: при
    // деплое всегда 0, растёт только в рантайме из анонсов 0x606, которые
    // рассылает сам новорождённый пул. Биржа его не выставляет и занизить
    // не может — иначе каскад можно было бы обрезать.
    maxPoolId: uint16
    deals: map<uint64, DealData>
    dealsCount: uint32       // FUNDING/FUNDED сделки, используемые для fee allocation
    activeDealsCount: uint32 // активные сделки; EXPIRED tombstones сюда не входят
    resultState: uint2    // RS_PENDING / RS_PROPOSED / RS_DISPUTED / RS_RESOLVED
    scoreHome: int16      // sports only; -1:-1 = void
    scoreAway: int16      // sports only; -1:-1 = void
    predictionResult: uint2 // 0=none, 1=yes, 2=no, 3=cancel
    proposedAt: uint32    // unix timestamp последнего ProposeResult
    challengedAt: uint32  // unix timestamp Challenge (0 если не было)
    eventType: uint10     // тип события (0=sport, 100=prediction, 101-105=up_down); max 1023
    actors: cell
}

fun Storage.load(): Storage {
    return Storage.fromCell(contract.getData());
}

fun Storage.save(self) {
    contract.setData(self.toCell());
}

fun loadActors(storage: Storage): Actors {
    return Actors.fromCell(storage.actors);
}

// mutate обязателен: без него storage передаётся по значению, изменение
// уходит в локальную копию, и storage.save() у вызывающего записывает прежний
// actors. Именно так терялся challenger, выставленный в ветке 0x601, из-за чего
// DISPUTE_DEPOSIT при OracleResolve уходил на нулевой адрес.
fun Storage.saveActors(mutate self, actors: Actors) {
    self.actors = actors.toCell();
}

// --- КАСКАД: ДЕРИВАЦИЯ И АУТЕНТИФИКАЦИЯ СОСЕДЕЙ ---

// addr_std с workchain 0 и нулевым хешем — ровно то, что кладётся в
// Actors.challengerVault при деплое (см. signer/src/event-pool.ts). Это НЕ addr_none.
fun zeroAddress(): address {
    return address.fromWorkchainAndHash(0, 0);
}

// Initial data соседнего пула. У пулов одной пары совпадает всё, кроме
// poolIndex: startTime, eventId, market, eventType и actors одинаковы по
// построению, а динамическая часть при деплое была нулевой.
//
// Два поля требуют внимания:
//   - challenger подставляется НУЛЕВЫМ, а не текущим: в момент деплоя он был
//     таким, а мы восстанавливаем именно initial data;
//   - maxPoolId подставляется НУЛЁМ по той же причине — он растёт в рантайме
//     и в адрес не входит.
// Раскладка обязана совпадать с contract/scripts/build-event-pool.ts и
// signer/src/event-pool.ts. Собираем builder'ом явно, а не Storage.toCell(),
// чтобы соответствие этим двум файлам читалось построчно.
fun siblingInitData(storage: Storage, actors: Actors, siblingIndex: int): cell {
    val initActors = beginCell()
        .storeAddress(actors.exchangeWallet)
        .storeAddress(zeroAddress())
        .storeAddress(actors.oracleWallet)
        .storeRef(actors.creatorRef)
    .endCell();
    return beginCell()
        .storeUint(storage.startTime, 32)
        .storeUint(storage.eventId, 64)
        .storeUint(storage.market, 64)
        .storeUint(siblingIndex, 16)
        .storeUint(0, 16)   // maxPoolId
        .storeUint(0, 1)    // deals: пустой словарь
        .storeUint(0, 32)   // dealsCount
        .storeUint(0, 32)   // activeDealsCount
        .storeUint(0, 2)    // resultState = RS_PENDING
        .storeInt(0, 16)    // scoreHome
        .storeInt(0, 16)    // scoreAway
        .storeUint(0, 2)    // predictionResult
        .storeUint(0, 32)   // proposedAt
        .storeUint(0, 32)   // challengedAt
        .storeUint(storage.eventType, 10)
        .storeRef(initActors)
    .endCell();
}

fun siblingAddress(storage: Storage, actors: Actors, siblingIndex: int): address {
    return AutoDeployAddress {
        workchain: BASECHAIN,
        stateInit: ContractState {
            code: contract.getCode(),
            data: siblingInitData(storage, actors, siblingIndex),
        },
    }.calculateAddress();
}

// Отправитель обязан быть тем пулом, чей индекс он назвал. Адрес в TON есть
// хеш (code, initial data), поэтому подделать нельзя: чтобы получить нужный
// адрес, пришлось бы реально задеплоить пул с этим индексом — то есть создать
// настоящего соседа. Тот же приём, которым jetton-wallet принимает
// internal_transfer только от адреса, который выводит сам (TEP-74).
fun assertSiblingSender(storage: Storage, actors: Actors, sender: address, fromPoolIndex: int) {
    assert(fromPoolIndex <= MAX_POOL_INDEX) throw ERR_POOL_INDEX_TOO_BIG;
    assert(fromPoolIndex != storage.poolIndex) throw ERR_NOT_SIBLING_POOL;
    assert(sender == siblingAddress(storage, actors, fromPoolIndex)) throw ERR_NOT_SIBLING_POOL;
}

// Число сообщений, которое разошлёт fanoutToSiblings: индексы 0..maxPoolId
// без самого себя.
fun fanoutMsgCount(storage: Storage): int {
    return storage.maxPoolId as int;
}

// Рассылает одно и то же тело всем известным соседям. Веером из одного пула,
// а не цепочкой: уже самоуничтожившийся пул рассылку не обрывает.
// NoBounce — как и все остальные сообщения контракта; промах по мёртвому пулу
// стоит FANOUT_MSG_COST и осядет на неинициализированном аккаунте.
fun fanoutToSiblings(storage: Storage, actors: Actors, body: cell) {
    var i: int = 0;
    while (i <= storage.maxPoolId as int) {
        if (i != storage.poolIndex as int) {
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: siblingAddress(storage, actors, i),
                value: FANOUT_MSG_COST,
                body: body,
            }).send(SEND_MODE_REGULAR);
        }
        i += 1;
    }
}

// Возврат залога челленджеру, если оракул изменил предложенный результат
// (значит челленджер был прав). Если подтвердил — залог остаётся в контракте.
//
// Проверка на нулевой адрес обязательна: после каскада заморозки в RS_DISPUTED
// оказываются и пулы, где своего челленджера не было, и без неё DISPUTE_DEPOSIT
// улетал бы на нулевой адрес при каждом принятом вердикте.
fun refundChallengerIfResultChanged(
    storage: Storage,
    actors: Actors,
    scoreHome: int,
    scoreAway: int,
    predictionResult: int
) {
    if (actors.challengerVault == zeroAddress()) { return; }
    val resultChanged =
        (storage.market == 0)
        ? hasSportsResultChanged(storage.scoreHome as int, storage.scoreAway as int, scoreHome, scoreAway)
        : hasPredictionResultChanged(storage.predictionResult as int, predictionResult);
    if (!resultChanged) { return; }
    createMessage({
        bounce: BounceMode.NoBounce,
        dest: actors.challengerVault,
        value: DISPUTE_DEPOSIT,
        body: beginCell().endCell(),
    }).send(SEND_MODE_REGULAR);
}

// Анонс себя соседям снизу при рождении. Срабатывает ровно один раз: maxPoolId
// стартует нулём, после рассылки становится равен собственному индексу, и
// условие перестаёт выполняться — последующие пополнения ничего не шлют.
// Пул 0 не анонсирует никого: ниже него никого нет.
//
// Направление «вниз» доверия не требует вообще: пул с индексом k знает, что
// индексы 0..k-1 существуют, — аллокатор выдаёт их плотно, и собственный
// индекс их подразумевает.
//
// Недофинансированный деплой падает на ассерте, а не тихо пропускает рассылку:
// иначе биржа занижением value обрезала бы каскад и вернула себе возможность
// не исполнять вердикт оракула на части пулов.
fun announceBirthIfNeeded(storage: Storage, actors: Actors, valueCoins: int): bool {
    val myIndex = storage.poolIndex as int;
    if (storage.maxPoolId as int >= myIndex) { return false; }
    assert(myIndex <= MAX_POOL_INDEX) throw ERR_POOL_INDEX_TOO_BIG;
    assert(valueCoins >= FANOUT_MSG_COST * myIndex) throw ERR_FANOUT_VALUE_TOO_LOW;

    val body = beginCell().storeUint(0x606, 32).storeUint(myIndex, 16).endCell();
    var i: int = 0;
    while (i < myIndex) {
        createMessage({
            bounce: BounceMode.NoBounce,
            dest: siblingAddress(storage, actors, i),
            value: FANOUT_MSG_COST,
            body: body,
        }).send(SEND_MODE_REGULAR);
        i += 1;
    }

    var updated = storage;
    updated.maxPoolId = myIndex;
    updated.save();
    return true;
}

// --- ОПРЕДЕЛЕНИЕ ПОБЕДИТЕЛЯ ---

// Возвращает: 1 = BUY побеждает, 0 = SELL побеждает, -1 = push (возврат обоим).
//
// Конвенция биржи: SELL = бэкинг (выигрывает когда исход случился),
//                  BUY  = лай    (выигрывает когда исход НЕ случился).
// Исключение: TOTAL (betType 2,3) — BUY бэкит выбранную сторону (OVER/UNDER).
//
// betParam кодирует рынок со стороны BUY-ордера (по данным из orders_ton):
//   0 (1X2):  0=хозяева, 1=ничья, 2=гости
//   1 (DC):   0=1X, 1=X2, 2=12
//   2 (OVER): порог × 10
//   3 (UNDER):порог × 10
//   4 (HCAP_HOME): гандикап × 10 + 1000
//   5 (HCAP_AWAY): гандикап × 10 + 1000
//   6 (CS):   (home << 8) | away
//   7 (EO):   0=чёт, 1=нечёт
fun isWinForBuy(betType: int, betParam: int, scoreHome: int, scoreAway: int, predictionResult: int): int {
    val total: int = scoreHome + scoreAway;

    if (betType == 0) { // RESULT_1X2 — BUY = лай: выигрывает когда исход НЕ betParam
        val result = (scoreHome > scoreAway) ? 0 : ((scoreHome < scoreAway) ? 2 : 1);
        return (result != betParam) ? 1 : 0;
    }

    if (betType == 1) { // DOUBLE_CHANCE — BUY = лай: выигрывает только когда случился исключённый исход
        val result = (scoreHome > scoreAway) ? 0 : ((scoreHome < scoreAway) ? 2 : 1);
        val wins =
            (betParam == 0) ? (result == 2) :   // 1X исключает гостей: BUY wins когда гости
            (betParam == 1) ? (result == 0) :   // X2 исключает хозяев: BUY wins когда хозяева
            (result == 1);                       // 12 исключает ничью:  BUY wins когда ничья
        return wins ? 1 : 0;
    }

    if (betType == 2) { // TOTAL_OVER — BUY = бэкинг OVER: выигрывает когда total > порог
        val total10 = total * 10;
        if (total10 == betParam) { return -1; }
        return (total10 > betParam) ? 1 : 0;
    }

    if (betType == 3) { // TOTAL_UNDER — BUY = бэкинг UNDER: выигрывает когда total < порог
        val total10 = total * 10;
        if (total10 == betParam) { return -1; }
        return (total10 < betParam) ? 1 : 0;
    }

    if (betType == 4) { // HANDICAP_HOME — BUY = лай: выигрывает когда хозяева НЕ выигрывают с форой
        val h: int = betParam - 1000;
        val eff: int = scoreHome * 10 + h - scoreAway * 10;
        if (eff == 0) { return -1; }
        return (eff < 0) ? 1 : 0;
    }

    if (betType == 5) { // HANDICAP_AWAY — BUY = лай: выигрывает когда гости НЕ выигрывают с форой
        val h: int = betParam - 1000;
        val eff: int = scoreAway * 10 + h - scoreHome * 10;
        if (eff == 0) { return -1; }
        return (eff < 0) ? 1 : 0;
    }

    if (betType == 6) { // EXACT_SCORE — BUY = лай: выигрывает когда счёт НЕ совпал
        val predHome: int = betParam >> 8;
        val predAway: int = betParam & 0xFF;
        return ((predHome != scoreHome) || (predAway != scoreAway)) ? 1 : 0;
    }

    if (betType == 7) { // EVEN_ODD — BUY = лай: выигрывает когда чётность НЕ совпала
        return ((total % 2) != betParam) ? 1 : 0;
    }

    if (betType == 8) { // PREDICTION — BUY = ставка на NO, SELL = ставка на YES
        if (predictionResult == 3) { return -1; }
        return (predictionResult == 2) ? 1 : 0;
    }
    throw ERR_INVALID_BET_TYPE; // betType 9–15 не поддерживается
}

fun hasSportsResultChanged(oldHome: int, oldAway: int, msgHome: int, msgAway: int): bool {
    return msgHome != oldHome || msgAway != oldAway;
}

fun hasPredictionResultChanged(oldResult: int, newResult: int): bool {
    return oldResult != newResult;
}

fun validateProposedResult(storage: Storage, msg: MsgProposeResult) {
    if (storage.market == 0) {
        assert(msg.predictionResult == 0) throw ERR_WRONG_STATE;
        // void = оба счёта -1; частичный -1 (один -1, другой нет) — невалидный void
        assert((msg.scoreHome == -1) == (msg.scoreAway == -1)) throw ERR_WRONG_STATE;
        return;
    }
    assert(msg.predictionResult != 0) throw ERR_WRONG_STATE;
}

fun validateResolvedResult(storage: Storage, msg: MsgOracleResolve) {
    if (storage.market == 0) {
        assert(msg.predictionResult == 0) throw ERR_WRONG_STATE;
        assert((msg.scoreHome == -1) == (msg.scoreAway == -1)) throw ERR_WRONG_STATE;
        return;
    }
    assert(msg.predictionResult != 0) throw ERR_WRONG_STATE;
}

fun doSettleByResult(storage: Storage, deal: DealData) {
    if (storage.market == 0) {
        doSettleSport(deal, storage.scoreHome as int, storage.scoreAway as int, storage.dealsCount as int, storage);
        return;
    }
    doSettlePrediction(deal, storage.predictionResult as int, storage.dealsCount as int, storage);
}

// Возвращает отклонённый входящий депозит, удерживая gas из самого депозита.
// Пустое тело заставляет Vault обработать платёж как third-party deposit и
// отправить exchange актуальный баланс через существующее уведомление 0x603.
fun refundRejectedDeposit(dest: address, received: int) {
    val refundValue: int = received - REJECT_REFUND_GAS_FEE;
    if (refundValue > 0) {
        createMessage({
            bounce: BounceMode.NoBounce,
            dest: dest,
            value: refundValue,
            body: beginCell().endCell(),
        }).send(SEND_MODE_REGULAR);
    }
}

// Уведомление scanner'у является единственным подтверждением, после которого
// backend вправе убрать PENDING-сделку из статистики и поставить SYSTEM_CANCEL.
fun notifyDealExpired(storage: Storage, dealId: int, reason: int) {
    createMessage({
        bounce: BounceMode.NoBounce,
        dest: loadActors(storage).exchangeWallet,
        value: 0,
        body: beginCell()
            .storeUint(0x113, 32)
            .storeUint(dealId, 64)
            .storeUint(reason, 8)
        .endCell(),
    }).send(SEND_MODE_PAY_FEES_SEPARATELY);
}

// Для monitor-вызова от exchange совмещаем DealExpired и возврат gas в одном
// сообщении. Это оставляет на бирже только фактические network fees и не даёт
// серии timeout'ов сжигать фиксированные 0.01 TON на каждую сделку.
fun notifyDealExpiredReturningGas(storage: Storage, dealId: int, reason: int) {
    createMessage({
        bounce: BounceMode.NoBounce,
        dest: loadActors(storage).exchangeWallet,
        value: 0,
        body: beginCell()
            .storeUint(0x113, 32)
            .storeUint(dealId, 64)
            .storeUint(reason, 8)
        .endCell(),
    }).send(SEND_MODE_CARRY_ALL_REMAINING_MESSAGE_VALUE);
}

// Возвращаем вызывающему attached gas за вычетом фиксированного execution fee.
// Точная сумма безопаснее mode 64: она не может захватить collateral пула и
// оставляет достаточно средств для DealExpired notification.
fun returnExpireGas(caller: address, received: int) {
    val refundValue: int = received - EXPIRE_CALL_GAS;
    if (refundValue > 0) {
        createMessage({
            bounce: BounceMode.NoBounce,
            dest: caller,
            value: refundValue,
            body: beginCell().endCell(),
        }).send(SEND_MODE_REGULAR);
    }
}

// Очищаем числовую часть завершившейся сделки. Адреса оставляем, чтобы
// ExpireDeal оставался идемпотентным и мог аутентифицировать участников.
fun toExpiredTombstone(deal: DealData): DealData {
    return DealData {
        state: DS_EXPIRED,
        fundingDeadline: deal.fundingDeadline,
        buyVault: deal.buyVault,
        sellVault: deal.sellVault,
        betType: 0,
        betParam: 0,
        feeBuyPct: 0,
        feeSellPct: 0,
        amounts: DealAmounts {
            amountBuy: 0,
            amountSell: 0,
            depositedBuy: 0,
            depositedSell: 0,
        }.toCell(),
    };
}

// Возвращает только реально полученные депозиты, затем оставляет tombstone.
// doRefund удерживает TRANSFER_GAS_FEE из депозитов участников, поэтому общий
// баланс EventPool и exchange не субсидирует timeout/ошибку финансирования.
fun expireStoredDeal(storage: Storage, dealId: int, deal: DealData) {
    doRefund(deal);
    storage.deals.set(dealId, toExpiredTombstone(deal));
    if (storage.dealsCount > 0) {
        storage.dealsCount -= 1;
    }
    if (storage.activeDealsCount > 0) {
        storage.activeDealsCount -= 1;
    }
    storage.save();
}

// --- ТОЧКА ВХОДА ---

fun onInternalMessage(in: InMessage) {
    val sender = in.senderAddress;
    val configStorage = Storage.load();
    val configActors = loadActors(configStorage);
    validateCreatorData(configActors, loadCreatorData(configActors));

    // Пустое тело = депозит TON (пинг активации от exchange).
    if (in.body.isEmpty()) {
        var storage = Storage.load();
        val actors = loadActors(storage);
        assert(actors.oracleWallet != actors.exchangeWallet) throw ERR_INVALID_CONFIG;
        // Первое сообщение от биржи — это деплой: анонсируем себя соседям снизу.
        var announced = false;
        if (sender == actors.exchangeWallet) {
            announced = announceBirthIfNeeded(storage, actors, in.valueCoins);
        }
        // Остаток возвращаем только если анонсов не было. Вернуть его вместе с
        // ними нельзя: mode 64 отдаёт весь остаток входящего сообщения, не зная
        // про уже отправленные анонсы, и action phase падает с кодом 37.
        // Пул, оплативший рождение, остаток оставляет себе — ему всё равно
        // нужен баланс на storage rent и собственные уведомления.
        if (!announced && sender == actors.exchangeWallet && in.valueCoins < DEPLOY_THRESHOLD) {
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: sender,
                value: 0,
                body: beginCell().endCell(),
            }).send(SEND_MODE_CARRY_ALL_REMAINING_MESSAGE_VALUE);
        }
        return;
    }

    val op = in.body.preloadUint(32);
    var bodySlice = in.body;

    // Текстовый комментарий (op==0) — деплой или пополнение.
    if (op == 0) {
        var storage = Storage.load();
        val actors = loadActors(storage);
        assert(actors.oracleWallet != actors.exchangeWallet) throw ERR_INVALID_CONFIG;
        // Первое сообщение от биржи — это деплой: анонсируем себя соседям снизу.
        var announced = false;
        if (sender == actors.exchangeWallet) {
            announced = announceBirthIfNeeded(storage, actors, in.valueCoins);
        }
        // Остаток возвращаем только если анонсов не было. Вернуть его вместе с
        // ними нельзя: mode 64 отдаёт весь остаток входящего сообщения, не зная
        // про уже отправленные анонсы, и action phase падает с кодом 37.
        // Пул, оплативший рождение, остаток оставляет себе — ему всё равно
        // нужен баланс на storage rent и собственные уведомления.
        if (!announced && sender == actors.exchangeWallet && in.valueCoins < DEPLOY_THRESHOLD) {
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: sender,
                value: 0,
                body: beginCell().endCell(),
            }).send(SEND_MODE_CARRY_ALL_REMAINING_MESSAGE_VALUE);
        }
        return;
    }

    // --- 0x105: DepositForDeal (от vault-контракта) ---
    if (op == 0x105) {
        val msg = MsgDepositForDeal.fromSlice(bodySlice);

        var storage = Storage.load();
        var dealOpt = storage.deals.get(msg.dealId);

        var deal: DealData;
        var amounts: DealAmounts;
        if (!dealOpt.isFound) {
            assert(msg.dealId > 0) throw ERR_INVALID_DEAL_ID;
            assert(msg.feeBuyPct <= 5) throw ERR_INVALID_CONFIG;
            assert(msg.feeSellPct <= 5) throw ERR_INVALID_CONFIG;

            // Первый депозит задаёт сохранённый exchange deadline. Контракт не
            // доверяет часам backend безгранично: слишком старые и слишком
            // далёкие значения завершают dealId tombstone'ом и возвращают TON.
            if (msg.fundingDeadline < blockchain.now() ||
                msg.fundingDeadline > blockchain.now() + MAX_DEADLINE_AHEAD) {
                refundRejectedDeposit(sender, in.valueCoins);
                val rejected = DealData {
                    state: DS_EXPIRED,
                    fundingDeadline: msg.fundingDeadline,
                    buyVault: msg.buyVault,
                    sellVault: msg.sellVault,
                    betType: 0,
                    betParam: 0,
                    feeBuyPct: 0,
                    feeSellPct: 0,
                    amounts: DealAmounts {
                        amountBuy: 0,
                        amountSell: 0,
                        depositedBuy: 0,
                        depositedSell: 0,
                    }.toCell(),
                };
                storage.deals.set(msg.dealId, rejected);
                storage.save();
                notifyDealExpired(storage, msg.dealId, EXPIRE_INVALID_DEADLINE);
                return;
            }

            amounts = DealAmounts {
                amountBuy: msg.amountBuy,
                amountSell: msg.amountSell,
                depositedBuy: 0,
                depositedSell: 0,
            };
            deal = DealData {
                state: DS_FUNDING,
                fundingDeadline: msg.fundingDeadline,
                buyVault: msg.buyVault,
                sellVault: msg.sellVault,
                betType: msg.betType,
                betParam: msg.betParam,
                feeBuyPct: msg.feeBuyPct,
                feeSellPct: msg.feeSellPct,
                amounts: amounts.toCell(),
            };
            storage.dealsCount += 1;
            storage.activeDealsCount += 1;
        } else {
            deal = dealOpt.loadValue();
            amounts = DealAmounts.fromCell(deal.amounts);
        }

        // Любой депозит после terminal state явно возвращается. Повторный вызов
        // не меняет состояние и не может повторить старый refund.
        if (deal.state == DS_EXPIRED || deal.state == DS_FUNDED) {
            refundRejectedDeposit(sender, in.valueCoins);
            return;
        }

        // Посторонний контракт не должен уметь отменить корректный первый
        // депозит: full rollback разрешён только сообщению ожидаемого Vault.
        if (sender != deal.buyVault && sender != deal.sellVault) {
            refundRejectedDeposit(sender, in.valueCoins);
            return;
        }

        // Оба сообщения формирует exchange. Любое расхождение deadline или
        // неизменяемых параметров означает повреждённую попытку funding:
        // возвращаем входящий TON и ранее принятый депозит, fail closed.
        if (msg.fundingDeadline != deal.fundingDeadline) {
            refundRejectedDeposit(sender, in.valueCoins);
            expireStoredDeal(storage, msg.dealId, deal);
            notifyDealExpired(storage, msg.dealId, EXPIRE_DEADLINE_MISMATCH);
            return;
        }
        if (msg.amountBuy != amounts.amountBuy || msg.amountSell != amounts.amountSell ||
            msg.buyVault != deal.buyVault || msg.sellVault != deal.sellVault ||
            msg.betType != deal.betType || msg.betParam != deal.betParam ||
            msg.feeBuyPct != deal.feeBuyPct || msg.feeSellPct != deal.feeSellPct) {
            refundRejectedDeposit(sender, in.valueCoins);
            expireStoredDeal(storage, msg.dealId, deal);
            notifyDealExpired(storage, msg.dealId, EXPIRE_PARAMETERS_MISMATCH);
            return;
        }

        // Поздний второй депозит сам завершает timeout: monitor не обязан
        // успеть раньше него. Оба участника оплачивают комиссии своих возвратов.
        if (blockchain.now() > deal.fundingDeadline) {
            refundRejectedDeposit(sender, in.valueCoins);
            expireStoredDeal(storage, msg.dealId, deal);
            notifyDealExpired(storage, msg.dealId, EXPIRE_TIMEOUT);
            return;
        }

        var funded = false;
        if (sender == deal.buyVault) {
            // Повтор одной стороны не суммируется и не может профинансировать
            // отсутствующего контрагента.
            if (amounts.depositedBuy > 0) {
                refundRejectedDeposit(sender, in.valueCoins);
                return;
            }
            if (in.valueCoins + DEPOSIT_TOLERANCE < amounts.amountBuy ||
                in.valueCoins > amounts.amountBuy + DEPOSIT_TOLERANCE) {
                refundRejectedDeposit(sender, in.valueCoins);
                expireStoredDeal(storage, msg.dealId, deal);
                notifyDealExpired(storage, msg.dealId, EXPIRE_INVALID_AMOUNT);
                return;
            }
            amounts.depositedBuy = in.valueCoins;
        } else if (sender == deal.sellVault) {
            if (amounts.depositedSell > 0) {
                refundRejectedDeposit(sender, in.valueCoins);
                return;
            }
            if (in.valueCoins + DEPOSIT_TOLERANCE < amounts.amountSell ||
                in.valueCoins > amounts.amountSell + DEPOSIT_TOLERANCE) {
                refundRejectedDeposit(sender, in.valueCoins);
                expireStoredDeal(storage, msg.dealId, deal);
                notifyDealExpired(storage, msg.dealId, EXPIRE_INVALID_AMOUNT);
                return;
            }
            amounts.depositedSell = in.valueCoins;
        }

        if (amounts.depositedBuy + DEPOSIT_TOLERANCE >= amounts.amountBuy &&
            amounts.depositedSell + DEPOSIT_TOLERANCE >= amounts.amountSell) {
            funded = true;
            deal.state = DS_FUNDED;
        }

        deal.amounts = amounts.toCell();
        storage.deals.set(msg.dealId, deal);
        storage.save();

        if (funded) {
            val actors = loadActors(storage);
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: actors.exchangeWallet,
                value: 0,
                body: beginCell()
                    .storeUint(0x110, 32)
                    .storeUint(msg.dealId, 64)
                .endCell(),
            }).send(SEND_MODE_PAY_FEES_SEPARATELY);
        }
        return;
    }

    // --- 0x300: ExpireDeal (exchange или Vault участника, только после deadline) ---
    if (op == 0x300) {
        val msg = MsgExpireDeal.fromSlice(bodySlice);
        var storage = Storage.load();
        val actors = loadActors(storage);
        // Не позволяем участникам спамить бесплатными expire-транзакциями за
        // счёт deploy reserve EventPool. Signer сейчас прикладывает 0.05 TON.
        assert(in.valueCoins >= EXPIRE_CALL_GAS) throw ERR_EXPIRE_GAS_TOO_LOW;
        val dealOpt = storage.deals.get(msg.dealId);

        if (!dealOpt.isFound) {
            // Когда оба Vault не отправили депозит, участников on-chain ещё нет.
            // Только exchange может закрыть такой dealId и оставить tombstone.
            assert(sender == actors.exchangeWallet) throw ERR_EXCHANGE_ONLY;
            assert(blockchain.now() > msg.fundingDeadline) throw ERR_EXPIRE_TOO_EARLY;
            val tombstone = DealData {
                state: DS_EXPIRED,
                fundingDeadline: msg.fundingDeadline,
                buyVault: actors.exchangeWallet,
                sellVault: actors.exchangeWallet,
                betType: 0,
                betParam: 0,
                feeBuyPct: 0,
                feeSellPct: 0,
                amounts: DealAmounts {
                    amountBuy: 0,
                    amountSell: 0,
                    depositedBuy: 0,
                    depositedSell: 0,
                }.toCell(),
            };
            storage.deals.set(msg.dealId, tombstone);
            storage.save();
            notifyDealExpiredReturningGas(storage, msg.dealId, EXPIRE_NO_DEPOSITS);
            return;
        }

        val deal = dealOpt.loadValue();
        assert(sender == actors.exchangeWallet || sender == deal.buyVault || sender == deal.sellVault) throw ERR_NOT_PARTICIPANT;
        if (deal.state == DS_EXPIRED) {
            // Идемпотентный повтор не инициирует ещё один refund/notification.
            returnExpireGas(sender, in.valueCoins);
            return;
        }
        assert(deal.state != DS_FUNDED) throw ERR_DEAL_ALREADY_FUNDED;
        assert(blockchain.now() > deal.fundingDeadline) throw ERR_EXPIRE_TOO_EARLY;
        expireStoredDeal(storage, msg.dealId, deal);
        if (sender == actors.exchangeWallet) {
            notifyDealExpiredReturningGas(storage, msg.dealId, EXPIRE_TIMEOUT);
        } else {
            notifyDealExpired(storage, msg.dealId, EXPIRE_TIMEOUT);
            returnExpireGas(sender, in.valueCoins);
        }
        return;
    }

    // --- 0x600: ProposeResult (только exchange; PENDING или PROPOSED без Challenge) ---
    if (op == 0x600) {
        val msg = MsgProposeResult.fromSlice(bodySlice);

        var storage = Storage.load();
        val actors = loadActors(storage);
        assert(sender == actors.exchangeWallet) throw ERR_EXCHANGE_ONLY;
        assert(storage.resultState == RS_PENDING || storage.resultState == RS_PROPOSED) throw ERR_WRONG_STATE;
        validateProposedResult(storage, msg);

        // Сбрасываем окно оспаривания только при изменении результата (Вариант B).
        // Re-propose с тем же результатом не продлевает challenge window —
        // иначе exchange мог бы откладывать выплаты бесконечно.
        val resultChanged = (storage.resultState == RS_PENDING) || (
            (storage.market == 0)
            ? hasSportsResultChanged(storage.scoreHome as int, storage.scoreAway as int, msg.scoreHome as int, msg.scoreAway as int)
            : hasPredictionResultChanged(storage.predictionResult as int, msg.predictionResult as int)
        );

        storage.resultState = RS_PROPOSED;
        storage.scoreHome = msg.scoreHome;
        storage.scoreAway = msg.scoreAway;
        storage.predictionResult = msg.predictionResult;
        if (resultChanged) {
            storage.proposedAt = blockchain.now();
        }
        storage.save();

        createMessage({
            bounce: BounceMode.NoBounce,
            dest: sender,
            value: 0,
            body: beginCell().endCell(),
        }).send(SEND_MODE_CARRY_ALL_REMAINING_MESSAGE_VALUE);
        return;
    }

    // --- 0x601: Challenge (участник сделки; только PROPOSED + в пределах окна; value == 10 TON) ---
    if (op == 0x601) {
        val msg = MsgChallenge.fromSlice(bodySlice);

        var storage = Storage.load();
        var actors = loadActors(storage);
        assert(storage.resultState == RS_PROPOSED) throw ERR_WRONG_STATE;
        assert(blockchain.now() <= (storage.proposedAt + getSettleDelay(storage, actors))) throw ERR_CHALLENGE_PERIOD_OVER;
        assert(in.valueCoins >= DISPUTE_DEPOSIT) throw ERR_DISPUTE_DEPOSIT_WRONG;
        // Заморозка соседей финансируется из самого залога: Vault пересылает
        // ровно DISPUTE_DEPOSIT и научить его большему нельзя, не сменив адреса
        // всех кошельков. Если семья пулов разрослась настолько, что залог её не
        // покрывает, Challenge отклоняется — видимый отказ вместо тихого
        // пропуска рассылки. При проде (10 TON) предел — 2000 пулов.
        assert(DISPUTE_DEPOSIT >= FANOUT_MSG_COST * fanoutMsgCount(storage))
            throw ERR_FANOUT_VALUE_TOO_LOW;

        val dealOpt = storage.deals.get(msg.dealId);
        assert(dealOpt.isFound) throw ERR_DEAL_NOT_FOUND;
        val deal = dealOpt.loadValue();
        assert(deal.state == DS_FUNDED) throw ERR_WRONG_STATE;
        assert(sender == deal.buyVault || sender == deal.sellVault) throw ERR_NOT_PARTICIPANT;

        storage.resultState = RS_DISPUTED;
        storage.challengedAt = blockchain.now();
        actors.challengerVault = sender;
        storage.saveActors(actors);
        storage.save();

        // Уведомляем exchange: ChallengeRaised (0x111) → scanner → ton-challenge-queue
        createMessage({
            bounce: BounceMode.NoBounce,
            dest: actors.exchangeWallet,
            value: 0,
            body: beginCell()
                .storeUint(0x111, 32)
                .storeUint(msg.dealId, 64)
                .storeAddress(sender)
            .endCell(),
        }).send(SEND_MODE_PAY_FEES_SEPARATELY);

        // Морозим соседей. Без этого их шестичасовые окна дотикали бы раньше,
        // чем оракул вынесет вердикт, и они выплатили бы по оспоренному
        // результату. Тела сообщения хватает одного на всех.
        fanoutToSiblings(storage, actors, beginCell()
            .storeUint(0x604, 32)
            .storeUint(storage.poolIndex, 16)
        .endCell());
        return;
    }

    // --- 0x604: FreezeForDispute (только от соседнего пула той же пары) ---
    // Спор в любом пуле останавливает расчёт во всех: результат один на событие.
    // Переиспользуем RS_DISPUTED с НУЛЕВЫМ challenger — отдельного состояния не
    // нужно, и из этого бесплатно вытекает всё остальное: Settle ждёт
    // DISPUTE_EMERGENCY и делает refund, оракул может резолвить любой пул,
    // а поздний ProposeResult от биржи отвергается (0x600 требует PENDING/PROPOSED).
    if (op == 0x604) {
        val msg = MsgFreezeForDispute.fromSlice(bodySlice);

        var storage = Storage.load();
        val actors = loadActors(storage);
        assertSiblingSender(storage, actors, sender, msg.fromPoolIndex as int);

        // PENDING тоже морозим: пул, задеплоенный после рассылки ProposeResult,
        // иначе принял бы поздний 0x600 и рассчитался по версии биржи.
        if (storage.resultState != RS_PENDING && storage.resultState != RS_PROPOSED) { return; }

        storage.resultState = RS_DISPUTED;
        storage.challengedAt = blockchain.now();
        // challenger НЕ трогаем: он остаётся нулевым, и это признак «заморожен
        // соседом, своего залога здесь нет».
        storage.save();
        return;
    }

    // --- 0x606: PoolBorn (только от соседнего пула той же пары) ---
    if (op == 0x606) {
        val msg = MsgPoolBorn.fromSlice(bodySlice);

        var storage = Storage.load();
        val actors = loadActors(storage);
        assertSiblingSender(storage, actors, sender, msg.fromPoolIndex as int);

        // Только вверх: счётчик монотонный, «забыть» о существующем пуле нельзя.
        if ((msg.fromPoolIndex as int) > (storage.maxPoolId as int)) {
            storage.maxPoolId = msg.fromPoolIndex;
            storage.save();
        }
        return;
    }

    // --- 0x602: OracleResolve (только oracle; только DISPUTED) ---
    if (op == 0x602) {
        val msg = MsgOracleResolve.fromSlice(bodySlice);

        var storage = Storage.load();
        var actors = loadActors(storage);
        assert(sender == actors.oracleWallet) throw ERR_ORACLE_ONLY;
        assert(storage.resultState == RS_DISPUTED) throw ERR_WRONG_STATE;
        validateResolvedResult(storage, msg);
        // Рассылку вердикта финансирует оракул; остаток вернётся ему mode 64 ниже.
        assert(in.valueCoins >= FANOUT_MSG_COST * fanoutMsgCount(storage))
            throw ERR_FANOUT_VALUE_TOO_LOW;

        refundChallengerIfResultChanged(storage, actors, msg.scoreHome as int, msg.scoreAway as int, msg.predictionResult as int);

        storage.resultState = RS_RESOLVED;
        storage.scoreHome = msg.scoreHome;
        storage.scoreAway = msg.scoreAway;
        storage.predictionResult = msg.predictionResult;
        storage.save();

        // Уведомляем exchange: OracleResolved (0x112) → scanner → status=6
        createMessage({
            bounce: BounceMode.NoBounce,
            dest: actors.exchangeWallet,
            value: 0,
            body: beginCell()
                .storeUint(0x112, 32)
                .storeInt(msg.scoreHome, 16)
                .storeInt(msg.scoreAway, 16)
                .storeUint(msg.predictionResult, 2)
            .endCell(),
        }).send(SEND_MODE_PAY_FEES_SEPARATELY);

        // Разносим вердикт по соседям. Именно это делает механизм трастлессным:
        // 0x600 принимает только exchange, поэтому раньше исполнение решения
        // против биржи зависело от самой биржи.
        fanoutToSiblings(storage, actors, beginCell()
            .storeUint(0x603, 32)
            .storeUint(storage.poolIndex, 16)
            .storeInt(msg.scoreHome, 16)
            .storeInt(msg.scoreAway, 16)
            .storeUint(msg.predictionResult, 2)
        .endCell());

        createMessage({
            bounce: BounceMode.NoBounce,
            dest: sender,
            value: 0,
            body: beginCell().endCell(),
        }).send(SEND_MODE_CARRY_ALL_REMAINING_MESSAGE_VALUE);
        return;
    }

    // --- 0x603: AdoptVerdict (только от соседнего пула той же пары) ---
    // Принимается в любом состоянии, кроме уже RESOLVED. Это обязательно:
    // иначе десять оспоренных пулов потребовали бы десяти вызовов оракула,
    // то есть ровно того, чего каскад и избегает.
    if (op == 0x603) {
        val msg = MsgAdoptVerdict.fromSlice(bodySlice);

        var storage = Storage.load();
        val actors = loadActors(storage);
        assertSiblingSender(storage, actors, sender, msg.fromPoolIndex as int);
        if (storage.resultState == RS_RESOLVED) { return; }

        // Каждый пул сравнивает СВОЙ сохранённый результат с вердиктом: залог
        // возвращается по локальному состоянию, а не по состоянию соседа.
        refundChallengerIfResultChanged(storage, actors, msg.scoreHome as int, msg.scoreAway as int, msg.predictionResult as int);

        storage.resultState = RS_RESOLVED;
        storage.scoreHome = msg.scoreHome;
        storage.scoreAway = msg.scoreAway;
        storage.predictionResult = msg.predictionResult;
        storage.save();
        // Ретрансляции нет: рассылает только тот пул, что получил 0x602,
        // иначе число сообщений росло бы экспоненциально.
        // 0x112 тоже не шлём — сканер уже получил его от резолвнутого пула,
        // а resolved_at по инварианту ставится строго один раз.
        return;
    }

    // --- 0x700: Settle (permissionless) ---
    if (op == 0x700) {
        val msg = MsgSettle.fromSlice(bodySlice);

        var storage = Storage.load();

        val dealOpt = storage.deals.get(msg.dealId);
        assert(dealOpt.isFound) throw ERR_DEAL_NOT_FOUND;
        val deal = dealOpt.loadValue();
        assert(deal.state == DS_FUNDED) throw ERR_WRONG_STATE;

        if (storage.resultState == RS_PENDING) {
            // Emergency: exchange не предложил результат спустя getResultEmergencyDelay после старта — возврат средств
            assert(blockchain.now() >= storage.startTime + getResultEmergencyDelay(storage)) throw ERR_RESULT_NOT_SET;
            doRefund(deal);
        } else if (storage.resultState == RS_PROPOSED) {
            assert(blockchain.now() > (storage.proposedAt + getSettleDelay(storage, loadActors(storage)))) throw ERR_NOT_SETTLEABLE;
            doSettleByResult(storage, deal);
        } else if (storage.resultState == RS_DISPUTED) {
            assert(blockchain.now() >= (storage.challengedAt + DISPUTE_EMERGENCY)) throw ERR_NOT_SETTLEABLE;
            doRefund(deal);
        } else { // RS_RESOLVED
            doSettleByResult(storage, deal);
        }

        storage.deals.delete(msg.dealId);
        if (storage.activeDealsCount > 0) {
            storage.activeDealsCount -= 1;
        }
        storage.save();

        // EXPIRED tombstones остаются в map и блокируют поздние депозиты.
        // Поэтому завершение определяется числом активных сделок.
        if (storage.activeDealsCount == 0) {
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: loadActors(storage).exchangeWallet,
                value: 0,
                body: beginCell().storeUint(0, 32).storeSlice("Deals processed, contract deactivated").endCell(),
            }).send(SEND_MODE_CARRY_ALL_BALANCE | SEND_MODE_DESTROY);
        } else {
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: sender,
                value: 0,
                body: beginCell().endCell(),
            }).send(SEND_MODE_CARRY_ALL_REMAINING_MESSAGE_VALUE);
        }
        return;
    }

    // --- 0x500: WithdrawFees ---
    if (op == 0x500) {
        var storage = Storage.load();
        val actors = loadActors(storage);
        assert(sender == actors.exchangeWallet) throw ERR_EXCHANGE_ONLY;
        assert(storage.activeDealsCount == 0) throw ERR_WRONG_STATE;
        createMessage({
            bounce: BounceMode.NoBounce,
            dest: actors.exchangeWallet,
            value: 0,
            body: beginCell().storeUint(0, 32).storeSlice("Fees withdrawn, contract deactivated").endCell(),
        }).send(SEND_MODE_CARRY_ALL_BALANCE | SEND_MODE_DESTROY);
        return;
    }

    // --- 0xdeadbeef: DeactivateAndWithdraw ---
    // TODO(PROD): TEST-ONLY escape hatch. Remove this message and handler before
    // production because exchange can use it to transfer the entire EventPool
    // balance to its own address and destroy the contract.
    if (op == 0xdeadbeef) {
        var storage = Storage.load();
        val actors = loadActors(storage);
        assert(sender == actors.exchangeWallet) throw ERR_EXCHANGE_ONLY_DEACTIVATE;
        createMessage({
            bounce: BounceMode.NoBounce,
            dest: actors.exchangeWallet,
            value: 0,
            body: beginCell().storeUint(0, 32).storeSlice("Emergency deactivation, contract destroyed").endCell(),
        }).send(SEND_MODE_CARRY_ALL_BALANCE | SEND_MODE_DESTROY);
        return;
    }

    throw 0xffff;
}

// --- ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ ---

fun doSettleSport(deal: DealData, scoreHome: int, scoreAway: int, dealsCount: int, storage: Storage) {
    // void (аннулирование события) → возврат обоим
    if (scoreHome == -1 && scoreAway == -1) {
        doRefund(deal);
        return;
    }
    val outcome = isWinForBuy(deal.betType as int, deal.betParam as int, scoreHome, scoreAway, 0);
    if (outcome == -1) { // push
        doRefund(deal);
        return;
    }
    doPayout(deal, outcome, dealsCount, storage);
}

fun doSettlePrediction(deal: DealData, predictionResult: int, dealsCount: int, storage: Storage) {
    if (predictionResult == 3) {
        doRefund(deal);
        return;
    }
    val outcome = isWinForBuy(deal.betType as int, deal.betParam as int, 0, 0, predictionResult);
    if (outcome == -1) { // push
        doRefund(deal);
        return;
    }
    doPayout(deal, outcome, dealsCount, storage);
}

fun doPayout(deal: DealData, outcome: int, dealsCount: int, storage: Storage) {
    val actors = loadActors(storage);
    val creatorData = loadCreatorData(actors);
    validateCreatorData(actors, creatorData);

    val amounts = DealAmounts.fromCell(deal.amounts);
    val winner = (outcome == 1) ? deal.buyVault : deal.sellVault;
    val winnerDeposit: int = (outcome == 1) ? amounts.depositedBuy : amounts.depositedSell;
    val profit: int = (outcome == 1) ? amounts.depositedSell : amounts.depositedBuy;

    val winnerFeePct: int = (outcome == 1) ? deal.feeBuyPct as int : deal.feeSellPct as int;
    assert(winnerFeePct <= 5) throw ERR_INVALID_CONFIG;

    val deployShare: int = DEPLOY_FEE / dealsCount;
    val totalFee: int = profit * winnerFeePct / 100 + deployShare + TRANSFER_GAS_FEE;
    val sendAmount: int = winnerDeposit + profit - totalFee;

    // 1. Выплата победителю
    createMessage({
        bounce: BounceMode.NoBounce,
        dest: winner,
        value: sendAmount,
        body: beginCell().endCell(),
    }).send(SEND_MODE_REGULAR);
}

// Вернуть депозиты обоим участникам пропорционально (логика аналогична старому CancelSingle)
fun doRefund(deal: DealData) {
    val amounts = DealAmounts.fromCell(deal.amounts);
    val totalDeposited: int = amounts.depositedBuy + amounts.depositedSell;
    if (totalDeposited > 0) {
        val feeBuy: int = TRANSFER_GAS_FEE * amounts.depositedBuy / totalDeposited;
        val feeSell: int = TRANSFER_GAS_FEE - feeBuy;
        val sendBuy: int = amounts.depositedBuy - feeBuy;
        val sendSell: int = amounts.depositedSell - feeSell;
        if (sendBuy > 0) {
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: deal.buyVault,
                value: sendBuy,
                body: beginCell().endCell(),
            }).send(SEND_MODE_REGULAR);
        }
        if (sendSell > 0) {
            createMessage({
                bounce: BounceMode.NoBounce,
                dest: deal.sellVault,
                value: sendSell,
                body: beginCell().endCell(),
            }).send(SEND_MODE_REGULAR);
        }
    }
}

// --- GETTERS ---

/// Returns the event ID (uint64).
get fun eventId(): int {
    val storage = Storage.load();
    return storage.eventId as int;
}

/// Returns the wallet address of the exchange operator.
get fun exchangeWallet(): address {
    val storage = Storage.load();
    val actors = loadActors(storage);
    return actors.exchangeWallet;
}

/// Returns the wallet address of the Super Oracle arbitrator.
get fun oracleWallet(): address {
    val storage = Storage.load();
    val actors = loadActors(storage);
    return actors.oracleWallet;
}

/// Always false for pools of this code: user-generated events trade through amm_pool.tolk.
/// Kept so refund.html and older tooling can read any EventPool the same way.
get fun isUserEvent(): bool {
    val storage = Storage.load();
    val actors = loadActors(storage);
    val creatorData = loadCreatorData(actors);
    return creatorData.creatorWallet != actors.exchangeWallet;
}

/// Returns the wallet address of the event creator.
get fun creatorWallet(): address {
    val storage = Storage.load();
    val actors = loadActors(storage);
    val creatorData = loadCreatorData(actors);
    return creatorData.creatorWallet;
}

/// Returns the percentage of win profit allocated to the event creator (0..5%).
get fun creatorFeePct(): int {
    val storage = Storage.load();
    val actors = loadActors(storage);
    val creatorData = loadCreatorData(actors);
    return creatorData.creatorFeePct as int;
}

/// Returns the percentage of win profit allocated to the exchange operator (0..5%).
get fun exchangeFeePct(): int {
    val storage = Storage.load();
    val actors = loadActors(storage);
    val creatorData = loadCreatorData(actors);
    return creatorData.exchangeFeePct as int;
}

get fun deal(dealId: int): DealData? {
    val storage = Storage.load();
    val r = storage.deals.get(dealId as uint64);
    if (r.isFound) {
        return r.loadValue();
    }
    return null;
}

get fun count(): int {
    val storage = Storage.load();
    return storage.dealsCount;
}

get fun startTime(): int {
    val storage = Storage.load();
    return storage.startTime;
}

get fun market(): int {
    val storage = Storage.load();
    return storage.market;
}

get fun poolIndex(): int {
    val storage = Storage.load();
    return storage.poolIndex;
}

get fun maxPoolId(): int {
    val storage = Storage.load();
    return storage.maxPoolId;
}

get fun resultState(): int {
    val storage = Storage.load();
    return storage.resultState;
}

get fun proposedScore(): (int, int) {
    val storage = Storage.load();
    return (storage.scoreHome, storage.scoreAway);
}

get fun proposedPredictionResult(): int {
    val storage = Storage.load();
    return storage.predictionResult;
}

get fun challengeDeadline(): int {
    val storage = Storage.load();
    if (storage.resultState != RS_PROPOSED) { return 0; }
    return storage.proposedAt + getSettleDelay(storage, loadActors(storage));
}

// Когда Settle без предложенного результата начнёт делать refund (по типу события).
// Считается всегда, не только в RS_PENDING: страница возврата показывает срок заранее.
get fun resultEmergencyDeadline(): int {
    val storage = Storage.load();
    return storage.startTime + getResultEmergencyDelay(storage);
}

get fun disputeEmergencyDeadline(): int {
    val storage = Storage.load();
    if (storage.resultState != RS_DISPUTED) { return 0; }
    return storage.challengedAt + DISPUTE_EMERGENCY;
}
