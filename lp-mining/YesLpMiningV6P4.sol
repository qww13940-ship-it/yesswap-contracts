// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}
interface IPancakePair {
    function getReserves() external view returns (uint112 r0, uint112 r1, uint32 ts);
    function price1CumulativeLast() external view returns (uint256);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function totalSupply() external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}
interface IOldFarmMode { function migrationMode() external view returns (bool); }
interface IEsYES {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}
/// @notice V6 新增农场侧接收接口：只有 oldFarm 可调用，且只能给 user 本人记账 + mint YUSD。
interface INewFarm {
    function migrateIn(address user, uint256 usd, uint256[] calldata posIds, uint256[] calldata posUsd,
                        uint256[] calldata posMeta) external;
}


// ---------------- 自定义错误（custom error，替代 require 字符串以压缩 bytecode）----------------
error EBadSigLen();
error EBadS();
error EBadSig();
error EReentrant();
error EOnlyOwner();
error EZeroAddr();
error EFundFail();
error EYieldRange();
error EDailyCapRange();
error EMaxOverRange();
error EPhaseNotEnded();
error EPhaseEnded();            // P0-2：质押/续押时链上周越界
error EWeightOutsideWindow();  // F1：权重全排在结算窗口之后，拒绝烧日历
error ENothingToRescue();
error ERescueFail();
error ERescueTokenFail();
error EDailyReleaseCap();
error EWeeklyReleaseCap();
error EBadMonth();
error EPastMonth();
error EPhaseRange();
error ESignerUnset();
error EBadRef();
error EAlreadyBound();
error EExcluded();
error ELockDays();
error ENotStarted();
error EAmountZero();
error ELpTooSmall();
error ENoPrice();
error ELpTransferFail();
error ELockDaysRenew();
error ENoStake();
error EFreeTierNoLock();
error EStillLocked();
error EBadAmount();
error ELocked();
error ELpReturnFail();
error EBudgetExhausted();
error ENothingToSettle();
error ETreasury();
error ESettleImbalance();
error EInstantFail();
error ENothingReleased();
error EYesTransferFail();
error ENoPosition();
error EBadTo();
error ESurplus();
error ERescueTransferFail();
error EState();
error EBadNewFarm();
error EAlreadyMigrated();
error ENotMigrating();
error EMigCap();
error EMigPending();
error EBadPool();
    error EStakeFailed();
error EInsolvent();
error ESeedMismatch();


/// @title YES LP 挖矿 V6P4（V6P3 + 撤仓比例锁定 YUSD / 加 LP 比例解锁 / 暂停释放续走剩余时长）
/// @notice 计权口径 = 放入池子的 YES 数量 × 阶梯加成（不按美元价值）
/// @notice 日排放 = 池内 YES 储备 × 2%（= TVL 的 1%/天，币本位），受预算硬顶约束
/// @notice YUSD 灵魂绑定，领取即开始线性释放；LP 本金按仓位独立锁定
/// @notice 【USD 口径锚定】周发放与 YUSD 每日释放都按实时价格折算成 USD：
///         价格越高，同样 USD 预算折出的 YES 越少（地址级 1%/天额度见 capBase/capAcc/capDay）。
/// @notice 与 V7CT 的唯一结构变化：同一地址可同时持有多笔仓位（不同档位/不同锁定时间），
///         每笔仓位的领取与撤出互相独立；排放、动量、锁仓加成、早鸟、推荐加速、
///         每日/每周上限、罚没、rescue/info 等经济参数与算法全部沿用 V7CT。
/// @dev V6P4 撤仓锁定规则（替代 V6P3 的作废/销毁；不 burn、不减负债/已授予量、不缩 Grant.amt）：
///      1) withdraw 时按撤出比例把该仓位「未领取」YUSD（含已释放未兑 + 未释放）从原 Grant 拆出为锁定 Grant，
///         写入本次锁定记录 locks[user]（基数 = 本次撤出的 LP 数量）；
///      2) 锁定 Grant 的释放完全停表（冻结有效时钟 elapsed，claimEs/claimYes 都不可领取）；
///      3) 用户新增质押 LP X 时，按锁定记录顺序消耗基数：解锁比例 = min(1, 剩余 X / 记录基数)，
///         解锁部分挂到本次新仓位 posId 名下，以暂停点 elapsed 为起点续走原 Grant.span 的剩余时长；
///      4) 全部解锁后剩余锁定 Grant 清空；撤出的 LP 权重（含 accel 乘数）已由 _shrinkPosition 同比例缩减，
///         重新质押的新仓位按主站推荐树 accel 正常重算；锁定期间释放时钟冻结只影响 YUSD Grant，不影响权重。
/// @dev rescueToken 为受限救援通道（owner/guardian）：非核心 ERC20 可按需提取；
///      YES/LP 仅在「无未领计提（<1e9）+ 无 YUSD 负债 + 无质押 LP 本金（totalLpStaked==0）」时才允许迁移，
///      且迁移期禁止任何提取；不是任意提取。owner 权限应转交多签地址。
contract YesLpMiningV6P4 {
    string internal constant VERSION = "V6P4";
    IERC20       public immutable YES;
    IPancakePair public immutable LP;
    IPancakePair public immutable LP1;      // YES/WBNB 底池（poolId=1）
    IPancakePair public immutable CONV;     // WBNB/USDT 换算池
    IEsYES       public immutable esYES;
    bool internal immutable yesIsToken1;
    uint8        internal immutable orient; // bit0: LP token1=YES; bit1: LP1 token1=YES; bit2: CONV token0=USDT

    uint256 internal constant DAY = 86_400;        // 正式版零加速：1 天 = 86,400 秒
    uint256 internal constant WEEK = 604_800;    // 正式版零加速：1 周 = 604,800 秒（internal：省 EIP-170 字节，源码与构建一致）
    /// @notice TWAP 采样窗口（秒）。正式版 1 小时；CT 测试版由生成脚本改为 30 秒。
    uint256 internal constant TWAP_WINDOW = 3_600;
    /// @notice TWAP 最大陈旧时间（秒）：超过则拒绝用旧价结算/质押/领取，需先有新的池子成交更新 TWAP
    uint256 internal constant TWAP_MAX_AGE = 7 * DAY;
    uint256 internal constant D7_MAX_AGE = 30 * DAY;   // 审计 P1-2：7 天均价独立陈旧上限
    uint256 internal constant PRICE_GATE_BPS = 20;   // V6-04：结算价相对锚点的最大偏离（±0.2%），超出则钳制（不 revert）
    uint256 internal constant PRICE_BAND_BPS = 500;  // P1-1：两池 TWAP 价差上限 5%，超出则不出价
    uint256 internal constant HARD_MAX_WEEKS  = 104;      // 硬上限周数（正式 104；CT 生成脚本改为 520）
    uint256 internal constant IMPACT_BPS      = 200;      // 每日释放允许的最大价格冲击（2%）
    uint256 internal constant WEEK_CAP_BPS    = 200;      // 每周累计释放上限：池 YES 存量的 2%
    uint256 internal constant MAX_WEEK_OVER_BPS = 13_000; // 月度累计上限 = 月度预算总额 × 130%
    uint256 internal constant LOCK_SHORT_DAYS = 90;      // 可选锁仓 90 天
    uint256 internal constant LOCK_LONG_DAYS  = 180;     // 可选锁仓 180 天
    uint256 internal constant VEST_DAYS       = 360;     // YUSD 释放期：360 天线性释放（每天约 0.278%）
    uint256 internal constant MIN_LP_VALUE = 100e18;  // 正式版：最低 $100 等值 // CT 生成脚本改为 1e16
    uint256 internal constant INSTANT_BPS     = 4_000;    // 锁仓档：40% 即时给 YES，60% 用 360 天线性释放
    uint256 internal constant INSTANT_BPS_FREE = 2_000;   // 自由档：20% 即时给 YES，80% 用 360 天线性释放
    uint256 internal constant MIN_INSTANT_AGE_DAYS = 1;   // 防刷：质押满 1 天才给即时 YES（CT 版 1 天 = 8 秒）

    // 阶梯加成：按单笔放入的 YES 数量
    // 权重 = 质押的 YES 数量（1:1，不按数量加成）+ 推广加成
    // 推广业绩加速释放：下线质押的 YES 相对自己质押量越多，释放越快（最多 2 倍速 = 90 天）
    uint256 internal constant EARLY_LIMIT      = 100;     // 早鸟名额
    uint256 internal constant EARLY_BOOST_BPS  = 12_000;  // 早鸟权重 1.2x
    uint256 internal constant PERSONAL_WEEKS = 26;   // 个人窗口：stakeAt 起 26 周（JIT 前 2 周不计权，最多 25 个计权周）

    address public owner;
    /// @notice 营销钱包（不可变）：owner 丢失/放弃后仍可执行 rescueToken / migrateBudget /
    ///         setProgramWeeks(仅延长；缩短需 owner) / pause / unpause；不可被 owner 修改，也碰不到用户质押 LP、权重与预算分配逻辑。
    address public immutable GUARDIAN;
    address internal pendingOwner;      // 两段式 owner 移交：待接受者（acceptOwnership 生效）
    bool    public paused;            // 紧急暂停：禁止 stake/renew/claim/settle 与 withdraw（止血；恢复后由用户自撤）
    uint256 internal totalEsOutstanding;   // 已铸出、尚未兑换成 YES 的 YUSD 总量（1:1 负债）
    uint256 public startTime;
    function budget() public view returns (uint256) { return availEmission(); } // 动态预算＝金库余额−已铸负债−已计提未领（与实际可铸造同口径）
    uint256 public programWeeks = 104;   // V6P：程序周数上限（正式 104；周发放固定 200,000/52，预算约 52 周发完，超出后 settle 早退；可 owner/guardian 调整）
    uint256[24] internal monthWeekBudget;  // 逐月每周排放额（24 个月上限，可后台调整）
    event MonthBudgetSet(uint256 indexed month, uint256 weeklyAmount);
    event PriceClamped(uint256 prevAnchor, uint256 newAnchor, bool up);
    uint256 public emitted;       // 已发放 YES 数量（预算口径；与 YUSD/USD 面值无关）
    /// @notice 已计入 accEsPerWeight 的 USD 面值（YUSD 口径）。
    ///         不变量：emittedUsd == Σ 各仓位累计应计 == 每周 ΔaccEsPerWeight × 当周权重 / 1e18 之和。
    ///         修复 2026-12-14：原 `emitted` 记 YES 数量、pending 记 USD 面值，二者被误读为同一口径，
    ///         导致「emitted=7680 但只领到 2.31 YUSD」的假故障；新增本变量把两个口径分开。
    uint256 public emittedUsd;
    uint256 internal voidedUsd;       // F7：被单地址周上限截断、永不再发放的 USD 面值（审计 2026-12-14）
    uint256 public accruedUnclaimed;  // 已计提但尚未被领取的额度（预算硬护栏用）
    address internal refRegistry;        // 外置推荐关系注册表（0 表示不启用加速）
    uint256 public weeksSettled;
    uint32  internal curMonth;           // 当前结算月份索引（weeksSettled / 4，夹 5）
    uint256 internal monthReleased;      // 本自然月内已发放 YES 累计
    /// @notice 每周结算时记录的 YES/USDT 价格（1e18），用于 4 周（约30天）价格动量
    uint256 internal vestClock;          // YUSD 释放"有效时钟"（按价格系数累计）
    uint256 internal lastVestTs;         // 上次推进时钟的时间
    uint256 internal vestBps = 10_000;   // 当前释放速度系数（5000~15000）
    uint64  internal capWeek;            // 当前周额度对应的结算周
    uint256 internal weekCap;            // 本周累计释放上限（池 YES × 2% 快照）
    uint256 internal weekReleased;       // 本周已释放
    uint64  internal outflowDay;         // 当前"释放日"（自 startTime 起的天数）
    uint256 internal outflowToday;       // 今日已释放的 YES 总量
    uint256 public totalWeight;   // 权重合计（所有用户所有仓位）
    uint256 public totalLpStaked; // 用户仍押在合约里的 LP 本金合计（P1-2：rescueToken 护栏）
    uint256[2] internal totalLpPool; // 分池 LP 本金合计（0=USDT 池，1=WBNB 池）
    uint256 internal accEsPerWeight;
    uint256[2] internal anchorArr;    // 每池独立 YES/LP 锚点（防闪电贷拉储备作弊）
    uint256[3] internal twapPriceArr;    // 0=USDT池 1=WBNB池 2=WBNB/USDT换算池（1e18）
    uint256[3] internal twapCumArr;      // 各 pair 上次快照的 price1CumulativeLast
    uint256[3] internal twapTsArr;       // 各 pair 上次快照的区块时间戳
    uint256[3] internal twapUpdatedArr;  // 各槽上次刷新时刻（陈旧判定）
    uint256[3] internal d7CumArr;        // 近 7 天 TWAP 基线的累计价快照
    uint256[3] internal d7TsArr;         // 近 7 天 TWAP 基线的 pair 时间戳
    uint256[3] internal d7PriceArr;      // 最近一个已完成的 ≥7 天窗口 TWAP（0=数据不足，回退当前 TWAP）
    uint256 internal capYesSnap;         // 结算时两池 YES 储备快照（防闪电贷放大流出上限）
    uint256 public anchorPrice;          // V6P3：已知价 anchor（USDT/YES，1e18；0=待初始化）

    struct User {
        uint256 lpAmount;    // 聚合质押的 LP 数量
        uint256 yesAmount;   // 聚合对应 YES 数量（用于展示与推广加速）
        uint256 weight;      // 聚合计权（= 各仓位 weight 之和）
        uint256 accEs;       // 聚合簿记（真正的拆分以 positions[i].accEs 为准）
        uint256 totalEs;     // 聚合已结算 YUSD 数量
        uint64  lockUntil;   // 展示用：最近一次质押/续押的锁定时间（以仓位为准）
        uint64  stakeAt;     // 首次质押时间（防刷用）
        uint8   tier;        // 展示用：最近一次质押的档位（以仓位为准）
    }
    /// @notice 单笔仓位。每笔仓位独立计权、独立锁定、独立领取/撤出。
    struct Position {
        uint256 lpAmount;    // 本仓位 LP 数量
        uint256 yesAmount;   // 本仓位对应 YES 数量（入场时按 YES/LP 折算）
        uint256 capUsd;      // 本仓位每日上限的美元基数
        uint256 weight;      // 本仓位计权
        uint256 accEs;       // 本仓位已结算到 accEsPerWeight 的进度
        uint256 totalEs;     // 本仓位累计结算出的 YUSD（含即时部分）
        uint64  lockUntil;   // 本仓位锁定到期时间（自由档为 0）
        uint64  stakeAt;     // 本仓位质押时间（即时额度防刷按仓位计）
        uint8   tier;        // 0=自由档（无锁） 1=锁 90 天 2=锁 180 天
        uint8   poolId;      // 所属底池：0=YES/USDT，1=YES/WBNB
        uint32  wExp;        // V6P：个人窗口到期周 = floor((stakeAt-startTime)/WEEK)+PERSONAL_WEEKS
        uint32  capActWeek;  // P1-5：本仓位 capUsd 进入 totalCapBase 的周（0=未调度）
        bool    active;      // 仍有本金；全部撤出后为 false（历史 Grant 仍可领取）
    }
    /// @dev usdValue：该 Grant 的美元价值（18 位），创建时按实时价格锁定；
    ///      每日释放的是 USD（usdValue ÷ 释放天数），再按领取时实时价格折回 YES → 价格越高领到的 YES 越少。
    struct Grant { uint64 ts; uint192 amt; uint192 claimed; uint256 clockAt; uint256 posId; } // amt/claimed 均为 YUSD 美元面值(1e18=$1)

    mapping(address => User)         internal users;
    mapping(address => Position[])   public positions;   // 地址 → 仓位列表（posId = 下标）
    mapping(address => Grant[])      internal grants;
    /// @notice V6P4 锁定基数（账户级聚合）：locks[user] = 已撤出 LP 中尚未用新质押解锁的基数（加多少解锁多少）
    mapping(address => uint256) internal locks;
    uint256 internal constant LOCK_BONUS_SHORT_BPS = 1_000;  // 90 天锁仓权重 +10%（1.1×）
    uint256 internal constant LOCK_BONUS_LONG_BPS  = 3_000;  // 180 天锁仓权重 +30%（1.3×）
    mapping(address => bool)   public excluded;   // 排除名单：禁止 stake、不计发奖励
    mapping(address => mapping(uint256 => uint32)) internal posStartWeek;  // R8：仓位起算周（仅从下一周计权）
    uint256 internal lastWeekPrice;   // 最近一次结算的收盘价（动量基准）
    uint256[HARD_MAX_WEEKS + 2] internal accAtWeek;  // V6P：每周结算后的 accEsPerWeight 快照（下标=周序号）
    mapping(uint32 => uint256) internal wAdd;
    mapping(uint32 => uint256) internal capAddAtWeek;   // P1-5：按周延迟进入 totalCapBase 的额度基数
    mapping(uint32 => uint256) internal wProrate;   // R8：首周按时间比例未计权的剩余权重                             // R8：按周累计起始权重
    uint32 internal wMax;                                                 // R8：已出现的最大起始周
    uint32 internal maxWExp;                                             // V6P：已有仓位的最大个人到期周（setProgramWeeks 不得缩到其前）
    // ---- V6 紧急迁移（仅 YUSD 负债，不搬 LP；迁移期 withdraw 同样禁止）----
    address public newFarm;            // 迁移目标农场
    bool    public migrationMode;      // 迁移期：禁止领取/发放/续押/撤出（LP 由 finalize 后恢复 withdraw）
    uint256 internal migrationCap;       // 迁移总量上限（开启时按当时负债快照）
    uint256 internal migratedTotalUsd;   // 已迁出 YUSD 面值累计
    mapping(address => bool)    public migrated;      // 防重放：一个地址只迁一次
    // ---- 新农场侧（oldFarmAddr=0 表示普通正式农场，不接收迁移）----
    mapping(address => uint256) public migratedInUsd; // 迁入用户剩余 YUSD 面值
    mapping(address => uint256) internal migratedTotalIn;      // 迁入总额（vest 计算基数）
    mapping(address => uint256) internal migratedStartClock;   // 迁入时的 vestClock 起点
    // 注：原 migratedPosUsd 逐仓位映射只写不读（合约逻辑只用 migratedInUsd 聚合值），
    //     为 EIP-170 删除；posIds 参数保留以兼容旧农场调用与长度校验。
    // 注：原 public migratedPosMeta 只写不读，已删除以省 EIP-170 字节；参数位保留以兼容旧农场调用。

    mapping(address => bool)   internal earlyExitAllowed;
    mapping(address => bool)   internal isEarlyBird;
    uint256 internal earlyBirdCount;
    address[] internal stakers;
    mapping(address => bool) internal inStakers;
    uint256 internal pruneCursor;
    mapping(address => uint256) internal prunePosCursor;   // P1-4：地址内仓位游标
    /// @notice V6P v2：地址级时间加权 1%/天额度账本（同地址全部仓位共享；USD 18 位）
    ///         capBase=固化本金对应的日额度基数；capAcc=已解锁未用额度；capDay=上次结算自然日
    mapping(address => uint256) internal capBase;
    mapping(address => uint256) internal capAcc;
    mapping(address => uint256) internal capDay;
    uint256 public totalCapBase;   // P1-5：池内已进入计权期的 capBase 合计（周 room=7×totalCapBase）；JIT 通过 capAddAtWeek 延迟加入

    event V9Forfeited(address indexed u, uint256 indexed posId, uint256 amount, uint256 burned);   // 历史事件保留声明，V6P4 不再触发（未领取改为锁定而非作废/销毁）
    // ---- V8 多仓位事件 ----
    event PositionStaked(address indexed u, uint256 indexed posId, uint256 lp, uint256 yes, uint256 weight, uint64 lockUntil, uint256 lockDays, uint8 tier);
    event PosClaimEs(address indexed u, uint256 indexed posId, uint256 instant, uint256 es);
    event PosClaimYes(address indexed u, uint256 indexed posId, uint256 amount);
    event PosWithdrawn(address indexed u, uint256 indexed posId, uint256 lp, bool early);
    event AccrualVoided(address indexed u, uint256 indexed posId, uint256 usd);
    event RefRegistrySet(address indexed registry);

    uint256 private _locked;
    function _enter() internal { if (_locked != 0) revert EReentrant(); _locked = 1; }
    modifier nonReentrant() { _enter(); _; _locked = 0; }
    function _authOwner() internal view { if (msg.sender != owner) revert EOnlyOwner(); }
    modifier onlyOwner() { _authOwner(); _; }
    function _authGuard() internal view { if (!(msg.sender == owner || msg.sender == GUARDIAN)) revert EOnlyOwner(); }
    modifier onlyOwnerOrGuardian() { _authGuard(); _; }
    function _notPaused() internal view { if (paused) revert EState(); }
    modifier whenNotPaused() { _notPaused(); _; }
    function _notMigrating() internal view { if (migrationMode || newFarm != address(0)) revert EState(); }
    modifier whenNotMigrating() { _notMigrating(); _; }

    address internal immutable oldFarmAddr;   // 仅 migrateIn 校验使用（getter 省略以省 EIP-170）
    /// @param expectedSeed0_ 部署前按同一快照计算的池0 LP 汇率种子（YES/LP，1e18）
    /// @param expectedSeed1_ 部署前按同一快照计算的池1 LP 汇率种子（YES/LP，1e18）
    constructor(address yes_, address pair_, address pair1_, address conv_, address esYES_, uint256 startTime_, uint256, address owner_, address guardian_, address oldFarm_, uint256 expectedSeed0_, uint256 expectedSeed1_) {
        if (oldFarm_ == address(this)) revert EBadNewFarm();
        if (oldFarm_ != address(0) && oldFarm_.code.length == 0) revert EBadNewFarm();
        oldFarmAddr = oldFarm_;
        if (!(guardian_ != address(0))) revert EZeroAddr();
        GUARDIAN = guardian_;
        if (!(yes_ != address(0) && pair_ != address(0) && pair1_ != address(0) && conv_ != address(0) && esYES_ != address(0))) revert EZeroAddr();
        // 允许初始预算为 0：先部署上线，任何人可随时通过 fund() 注入预算（预算 0 时停发）
        YES = IERC20(yes_);
        LP  = IPancakePair(pair_);
        LP1 = IPancakePair(pair1_);
        CONV = IPancakePair(conv_);
        esYES = IEsYES(esYES_);
        {
            bool a = LP.token1() == yes_;
            bool b = LP1.token1() == yes_;
            yesIsToken1 = a;
            address q0 = a ? LP.token0() : LP.token1();     // 池0 计价资产（USDT）
            address q1 = b ? LP1.token0() : LP1.token1();   // 池1 计价资产（WBNB）
            address c0 = CONV.token0();
            address c1 = CONV.token1();
            uint8 o = (a ? 1 : 0) | (b ? 2 : 0);
            if (c0 == q0 && c1 == q1) o |= 4;
            else if (!(c1 == q0 && c0 == q1)) revert EState();   // 换算池必须恰好是 WBNB/USDT
            orient = o;
        }
        // 价格锚anchorPrice保持 0：仅由TWAP fresh价初始化（不从未经TWAP校验的现货播种）
        if (!(owner_ != address(0))) revert EZeroAddr();
        owner = owner_;
        {
            // TWAP首帧：记录3个pair累计价/时间戳；LP汇率锚anchorArr在部署时按两池y/supply种下（R2-P1-01）
            // P1-R3-01：种子必须等于部署者按广播前快照传入的预期值，不一致直接 revert，防部署抢跑/前置 skew
            // 零供应/零储备池保持0（预期值也必须为0），且永不从瞬时y/supply回退初始化
            for (uint256 i; i < 3; ) {
                IPancakePair pr = _pair(uint8(i));
                uint256 cum0 = pr.price1CumulativeLast();
                twapCumArr[i] = cum0;
                d7CumArr[i] = cum0;
                (uint112 r0, uint112 r1, uint32 ts0) = pr.getReserves();
                twapTsArr[i] = ts0;
                d7TsArr[i] = ts0;
                if (i < 2) {
                    uint256 sup = pr.totalSupply();
                    uint256 seed;
                    if (sup > 0) seed = ((uint256(((orient >> i) & 1) == 1 ? r1 : r0)) * 1e18) / sup;
                    if (!(seed == (i == 0 ? expectedSeed0_ : expectedSeed1_))) revert ESeedMismatch();
                    anchorArr[i] = seed;
                }
                unchecked { ++i; }
            }
            (, uint256 yInit) = reserves();
            capYesSnap = yInit;
            weekCap = (yInit * WEEK_CAP_BPS) / 10_000;
        }
        startTime = startTime_;
        lastVestTs = block.timestamp;
        // 静态预算废弃：转入即计入
        // V6P：6 个月桶全部平铺为同一周率（正式固定 200,000/52，预算 52 周后顺延至 104 周硬顶；CT 8,900/520）
        uint256 flat = uint256(200_000e18) / 52;
        for (uint256 m; m < 6; ) { monthWeekBudget[m] = flat; unchecked { ++m; } }
    }

    /// @notice 部署种子 LP 汇率（YES/LP，1e18）；供部署后无需质押即可核验（P1-R3-01 / P2-R3-06）
    function seedRate(uint8 poolId) external view returns (uint256) { return anchorArr[poolId]; }

    // ---------------- 管理 ----------------
    function fund(uint256 amount) external {
        if (!(YES.transferFrom(msg.sender, address(this), amount))) revert EFundFail();
        // 转入即自动计入
    }
    /// @notice owner 两段式移交：第一步提名（不生效），第二步由 pendingOwner 调用 acceptOwnership。
    function transferOwnership(address newOwner_) external onlyOwner {
        if (!(newOwner_ != address(0) && newOwner_ != owner)) revert EZeroAddr();
        pendingOwner = newOwner_;
    }
    function acceptOwnership() external {
        if (!(msg.sender == pendingOwner && pendingOwner != address(0))) revert EOnlyOwner();
        owner = pendingOwner;
        pendingOwner = address(0);
    }
    /// @notice 紧急暂停（owner）。暂停期：禁止 stake/renew（新增质押）、claimEs/claimYes（发放）、settle、withdraw；
    function pause() external onlyOwnerOrGuardian {
        paused = true;
    }
    function unpause() external onlyOwnerOrGuardian {
        paused = false;
    }
    /// @notice 排除名单：禁止质押，且不参与发放（结算时跳过其仓位权重；已计提未领仍可领取）。
    ///         若该地址当前有权重，设置为 true 时先把其权重清零并结算到 accEs（不没收本金）。
    function setExcluded(address a, bool on) external onlyOwner { _setExcluded(a, on); }
    function _setExcluded(address a, bool on) internal {
        if (!(a != address(0) && a != address(this))) revert EZeroAddr();
        if (excluded[a] == on) return;
        if (on) {
            _accrueCap(a);
            Position[] storage ps = positions[a];
            uint256 cut;
            for (uint256 i; i < ps.length; ) {
                uint256 pw = ps[i].weight;
                if (pw > 0) {
                    // S-01：先按当前权重结算已计提收益，再清权重；否则 pending 永久灭失且负债不降
                    _settlePos(a, i, ps[i]);
                    wAdd[posStartWeek[a][i]] -= pw;   // F8：checked 减法，ΣwAdd 与 totalWeight 严格一致
                    cut += pw;
                    ps[i].weight = 0;
                }
                uint256 pc = ps[i].capUsd;
                if (pc > 0) {
                    ps[i].capUsd = 0;
                    if (pw > 0) capBase[a] -= pc;   // P1-5：只有计权仓位才在地址 capBase 中
                    _capOut(ps[i], pc);
                }
                unchecked { ++i; }
            }
            excluded[a] = true;
            if (cut > 0) { totalWeight -= cut; users[a].weight = 0; }
        } else {
            excluded[a] = false;
        }
    }

    function setEarlyExitAllowed(address a, bool on) external onlyOwner {
        earlyExitAllowed[a] = on;
    }
    /// @notice 推荐加速（bps）：外置 Registry 只读调用，未配置/调用失败/返回异常一律 0
    function accelBpsOf(address u) internal view returns (uint256 a) {
        address g = refRegistry;
        if (g == address(0)) return 0;
        (bool ok, bytes memory d) = g.staticcall(abi.encodeWithSignature("accelBpsOf(address)", u));
        if (ok && d.length == 32) {
            a = abi.decode(d, (uint256));
            if (a > 10_000) a = 10_000;   // S-06：registry 返回值封顶 10,000bps（2×），防 10× 稀释与溢出
        }
    }

    function setRefRegistry(address r) external onlyOwner {
        if (r != address(0) && r.code.length == 0) revert EBadNewFarm();   // S-06：拒绝 EOA 配置
        refRegistry = r;
        emit RefRegistrySet(r);
    }

    /// @notice 升级/迁移通道：owner 可提取本合约持有的任意 ERC20（含 YES、LP）任意金额。
    /// @dev owner 权限应转交多签。提取后若余额低于未兑付 YUSD 负债，后续 claimYes 会 revert，属预期。
    function rescueToken(address token, address to, uint256 amount) external onlyOwnerOrGuardian nonReentrant {
        if (!(token != address(0) && to != address(0))) revert EZeroAddr();
        if (migrationMode) revert EState();   // 迁移期 owner 不得提取任何资产（含被迁移负债对应的 YES）
        // 核心资产（YES/两个底池 LP）只有在毫无用户负债且无质押 LP 本金时才允许迁移；其他代币不受限
        if (token == address(YES) || token == address(LP) || token == address(LP1)) {
            // P1-5：允许 ≤2 wei 的除不尽灰尘（向下取整的必然余数，属于无主额度），否则迁移通道永久死锁
            if (!(accruedUnclaimed < 1e9 && totalEsOutstanding == 0 && totalLpStaked == 0)) revert ESurplus();   // 灰尘阈值：<1e-9 YES 视为 0（<=2 wei 旧阈值保留给整数除法余数）
        }
        (bool ok, bytes memory data) = token.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!(ok && (data.length == 0 || abi.decode(data, (bool))))) revert ERescueTokenFail();
    }

    /// @notice owner/guardian：把「未承诺余额」（金库余额 − 已铸负债 − 已计提未领）转到新农场，供迁移兜底。
    ///         只动预算，不动用户已质押的 LP（LP 始终由用户 withdraw 自撤）。
    function migrateBudget(address to) external onlyOwnerOrGuardian nonReentrant whenNotMigrating {
        if (!(to != address(0) && to != address(this))) revert EZeroAddr();
        // P2-1（20261215，v6.7 修正）：有负债时必须使用新鲜 TWAP 价（过期/未引导一律 ENoPrice，禁止缓存旧价高估抵押）；
        // 无负债时 priceE18()==0 下 _availAt(0) 直接返回当前 YES 余额，仍可迁移。
        uint256 p = _syncPrice();
        if (p == 0 && totalEsOutstanding + accruedUnclaimed > 0) revert ENoPrice();
        uint256 amt = _availAt(p);
        uint256 m = weeksSettled / 4; if (m > 5) m = 5;
        uint256 keep = monthWeekBudget[m] * 8;   // S-05：保留 8 周排放水位（不依赖 priceE18/weeklyEmission）
        if (!(amt > keep)) revert EBudgetExhausted();
        amt -= keep;
        if (!(YES.transfer(to, amt))) revert EFundFail();
    }

    // ---------------- V6 紧急迁移（YUSD 负债） ----------------
    /// @notice 开迁移：owner 指定新农场。迁移期禁止 stake/renew/settle/claim/withdraw；finalize 后恢复 withdraw。
    function setMigration(address farm) external onlyOwner {
        if (!(farm != address(0) && farm != address(this) && farm.code.length > 0)) revert EBadNewFarm();
        if (newFarm != address(0)) revert EState();
        newFarm = farm;
        migrationMode = true;
        migrationCap = esYES.totalSupply() + accruedUnclaimed;   // P3：同量纲负债上界（不再混入 budget() YES 数量）
    }

    /// @notice 按用户批量迁移 YUSD 负债：快照 = YUSD 余额 + 各仓位待结算 USD + 未领取 Grant 面值。
    ///   旧合约 burn 用户 YUSD → 新农场按同面值 mint 给用户本人 → 旧合约减负债并打 migrated 标记（防重放）。
    function emergencyMigrateYusd(address[] calldata users_) external onlyOwner nonReentrant {
        if (!(migrationMode && newFarm != address(0))) revert EState();
        for (uint256 i = 0; i < users_.length; ) {
            address a = users_[i];
            if (migrated[a]) revert EAlreadyMigrated();
            _migrateYusd(a);
            unchecked { ++i; }
        }
    }

    /// @dev 单用户迁移；逐仓位记录面值/锁定档位（meta=lockUntil<<8|tier），随迁随减旧负债。
    function _migrateYusd(address a) internal {
        Position[] storage ps = positions[a];
        uint256 n = ps.length;
        uint256[] memory ids = new uint256[](n);
        uint256[] memory amts = new uint256[](n);
        uint256[] memory metas = new uint256[](n);
        for (uint256 i = 0; i < n; ) {
            _settlePos(a, i, ps[i]);   // P2-2：先按个人窗口封顶结算并清零本仓未结 pending
            ids[i] = i;
            metas[i] = (ps[i].lockUntil << 8) | ps[i].tier;
            uint256 acc = accEsPerWeight;
            if (weeksSettled >= ps[i].wExp) acc = accAtWeek[ps[i].wExp];
            uint256 delta = acc > ps[i].accEs ? acc - ps[i].accEs : 0;
            if (delta > 0) { amts[i] = (ps[i].weight * delta) / 1e18; ps[i].accEs = acc; }
            unchecked { ++i; }
        }
        Grant[] storage gs = grants[a];
        for (uint256 i = 0; i < gs.length; ) {
            gs[i].claimed = gs[i].amt;   // N-01：Grant 已 mint 在 bal 内，只作废防重领
            unchecked { ++i; }
        }
        uint256 pend;
        for (uint256 i = 0; i < n; ) {
            pend += amts[i];   // 仅“未铸出”的仓位待结算 USD
            unchecked { ++i; }
        }
        uint256 bal = esYES.balanceOf(a);
        uint256 usd = bal + pend;
        if (usd == 0) return;   // P2：零负债用户不置 migrated 标记，避免 cancel 后永久 EAlreadyMigrated
        if (bal > 0) { esYES.burn(a, bal); totalEsOutstanding = totalEsOutstanding > bal ? totalEsOutstanding - bal : 0; }
        if (pend > 0) accruedUnclaimed = accruedUnclaimed > pend ? accruedUnclaimed - pend : 0;
        migrated[a] = true;
        migratedTotalUsd += usd;
        if (!(migratedTotalUsd <= migrationCap)) revert EMigCap();
        INewFarm(newFarm).migrateIn(a, usd, ids, amts, metas);
    }

    /// @notice 取消尚未迁出任何负债的迁移，恢复旧农场正常操作（防新农场故障/owner 误操作锁死）
    function cancelMigration() external onlyOwner {
        if (!(migrationMode && migratedTotalUsd == 0)) revert EState();
        newFarm = address(0);
        migrationMode = false;
        migrationCap = 0;
    }

    /// @notice 结束迁移：旧合约永久只读（whenNotMigrating 见 newFarm != 0），必须全部 YUSD 负债已迁出；
    ///         LP 本金仍由用户 withdraw 自撤。仅允许零负债/整数除法灰尘时 finalize。
    function finalizeMigration() external onlyOwner {
        if (!(migrationMode && newFarm != address(0))) revert EState();
        // P1-4：未迁移完 YUSD 负债时 finalize 会让未迁移用户永久领不到钱；只放行 <1e9 wei 的取整灰尘
        if (!(totalEsOutstanding < 1e9 && accruedUnclaimed < 1e9)) revert EMigPending();
        totalEsOutstanding = 0;
        accruedUnclaimed = 0;
        migrationMode = false;
    }

    /// @notice 新农场接收：仅 oldFarm 可调，且只给 user 本人 mint；逐仓位记录面值/锁定/档位。
    function migrateIn(address user, uint256 usd, uint256[] calldata posIds, uint256[] calldata posUsd,
                       uint256[] calldata) external {
        if (!(oldFarmAddr != address(0) && msg.sender == oldFarmAddr)) revert EOnlyOwner();
        {
            // S-03：旧农场必须处于迁移期；finalize 后 migrationMode=false，自动关闭再 mint 通道
            if (!(IOldFarmMode(msg.sender).migrationMode())) revert EState();
        }
        if (!(user != address(0)) || posIds.length != posUsd.length) revert EBadAmount();
        uint256 sum;
        for (uint256 i = 0; i < posIds.length; ) {
            sum += posUsd[i];
            unchecked { ++i; }
        }
        // P0-1：usd 含旧钱包 YUSD 余额，可大于未结算 pend 之和；完整 usd 作为迁移负债
        if (!(usd >= sum)) revert EBadAmount();
        if (!(usd > 0)) return;
        if (_syncPrice() == 0) revert ENoPrice();   // V6P3：按新 priceE18() 规则（带外/无价拒绝迁移入账）
        migratedInUsd[user] += usd;
        migratedTotalIn[user] += usd;
        if (migratedStartClock[user] == 0) migratedStartClock[user] = _clockNow();
        totalEsOutstanding += usd;   // 迁移负债纳入本农场负债账本
        uint256 capAdd = (usd * 200) / 10_000;   // F10：2%/日 cap（与首仓 capUsd 同口径）
        _accrueCap(user);                        // v2：先结旧额度，再并入地址基数（迁移无权重，不计入 totalCapBase）
        capBase[user] += capAdd;
        esYES.mint(user, usd);   // 同面值 mint 给用户本人
    }

    // ---------------- 视图 ----------------
    function _pair(uint8 i) internal view returns (IPancakePair) {
        return i == 0 ? LP : (i == 1 ? LP1 : CONV);
    }
    function _pairReserves(IPancakePair pr, bool direct) internal view returns (uint256 quote, uint256 yes) {
        (uint112 r0, uint112 r1,) = pr.getReserves();
        return direct ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }
    /// @notice 池储备视图。usdt = 池0 的 USDT 储备（兼容旧 ABI）；
    ///         yes = 两个底池 YES 储备之和（reserves/poolYes/impactCapYes/dailyOutflowCap 的 YES 储备均取两池合计）
    function reserves() public view returns (uint256 usdt, uint256 yes) {
        (usdt, yes) = _pairReserves(LP, yesIsToken1);
        (, uint256 y1) = _pairReserves(LP1, (orient & 2) != 0);
        yes += y1;
    }
    /// @notice 单槽价格：d7=false 用当前 TWAP 窗口（过期 >TWAP_MAX_AGE 返回 0）；
    ///         d7=true 只用最近完成 ≥7 天窗口均价（历史不足返回 0，独立新鲜度 D7_MAX_AGE，不受当前 TWAP 刷新影响）
    function _slotP(uint256 i, bool d7) internal view returns (uint256) {
        uint256 t = d7 ? d7TsArr[i] + D7_MAX_AGE : twapUpdatedArr[i] + TWAP_MAX_AGE;
        if (block.timestamp > t) return 0;
        return d7 ? d7PriceArr[i] : twapPriceArr[i];
    }
    /// @notice 单池 TWAP 价（USDT/YES，1e18）：池0 取 USDT 池；池1 = WBNB/YES × WBNB/USDT。
    function _poolPrice(uint8 poolId, bool d7) internal view returns (uint256) {
        if (poolId == 0) return _slotP(0, d7);
        uint256 a = _slotP(1, d7);
        uint256 b = _slotP(2, d7);
        if (a == 0 || b == 0) return 0;
        return (a * b) / 1e18;
    }
    /// @dev 价差是否在 a 的 bps 带内
    function _near(uint256 a, uint256 b, uint256 bps) internal pure returns (bool) {
        uint256 d = a > b ? a - b : b - a;
        return d * 10_000 <= a * bps;
    }
    /// @dev 两价价差 ≤ PRICE_BAND_BPS(5%，以 a=p0 为基准) 时取高者；任一方为 0 时返回另一方，超带返回 0
    function _hiBand(uint256 a, uint256 b) internal pure returns (uint256) {
        if (a == 0) return b;
        if (b == 0) return a;
        if (!_near(a, b, PRICE_BAND_BPS)) return 0;
        return a > b ? a : b;
    }
    /// @notice V6P3：TWAP 新鲜价 —— 3 槽全部 fresh 且两池价差 ≤ PRICE_BAND_BPS(5%) 才可用（恢复/确认路径）。
    function _twapAll() internal view returns (uint256) {
        uint256 p0 = _poolPrice(0, false);
        if (p0 == 0) return 0;
        uint256 p1 = _poolPrice(1, false);
        if (p1 == 0) return 0;
        return _hiBand(p0, p1);
    }
    /// @notice 单池现货价（USDT/YES，1e18）：池0=q0/y0；池1=(q1/y1)*cu/cw；无价返回 0
    function _spotP(uint8 i) internal view returns (uint256 px) {
        (uint256 q, uint256 y) = _pairReserves(_pair(i), ((orient >> i) & 1) == 1);
        if (!(q > 0 && y > 0)) return 0;
        px = (q * 1e18) / y;
        if (i == 1) {
            (uint256 cu, uint256 cw) = _pairReserves(CONV, (orient & 4) != 0);
            px = (cu > 0 && cw > 0) ? (px * cu) / cw : 0;
        }
    }
    /// @notice V6P3：现货价（两池都有价时价差 ≤5% 才用（取较高者），超带返回 0）。
    function _spotPrice() internal view returns (uint256) {
        return _hiBand(_spotP(0), _spotP(1));
    }
    /// @dev 现货价须在 anchorPrice 的 ±5% 带内；anchorPrice==0 时不出价；超带/无价返回 0
    function _inBand(uint256 p) internal view returns (uint256) {
        uint256 a = anchorPrice;
        if (a == 0) return 0;
        return _near(a, p, PRICE_BAND_BPS) ? p : 0;
    }
    /// @notice V6P3 出价规则：TWAP 新鲜（3 槽 fresh 且价差≤5%）直接用 TWAP；否则用现货价（带内）。
    function priceE18() public view returns (uint256) {
        uint256 tw = _twapAll();
        if (tw > 0) return tw;
        return _inBand(_spotPrice());
    }
    /// @dev 状态变更路径：仅 TWAP 3 槽 fresh 且两池价差 ≤5% 时把价格写入 anchor；
    ///      现货回退只用于读取/支付，不得累计移动 anchor（审计 P1-3）。
    function _syncPrice() internal returns (uint256 px) {
        px = _twapAll();
        if (px > 0) { anchorPrice = px; return px; }
        return _inBand(_spotPrice());
    }
    /// @notice 无权限同步已知价（主动推动 anchor 朝合格价格移动；单次现货幅度受限，TWAP 恢复除外）
    function syncPrice() external { _syncPrice(); }
    /// @notice 无权限刷新全部 TWAP 锚（两个底池 + 换算池），并同步已知价
    function pokeTwap() external {
        _updateTwap();
        _syncPrice();
    }

    /// @dev 单槽 TWAP 换算（UQ112x112 差分）
    function _twapCalc(uint256 i, uint256 dc, uint256 dt) internal view returns (uint256) {
        if (((orient >> i) & 1) == 1) return (dc * 1e18) / (dt << 112);
        return ((dt << 112) * 1e18) / dc;
    }
    /// @dev 逐个刷新 3 个 pair 的 PancakeV2 price1CumulativeLast（UQ112x112）差分 TWAP。
    ///      dt < TWAP_WINDOW 或 pair 未推进时间戳时不动，保留上一次有效均价。
    ///      同时维护 ≥7 天窗口基线：距基线满 7 天则算出新 7 天均价并重置基线（tumbling 累计窗口，非滚动）。
    function _updateTwap() internal {
        for (uint256 i; i < 3; ) {
            IPancakePair pr = _pair(uint8(i));
            uint256 cum = pr.price1CumulativeLast();
            (, , uint32 ts) = pr.getReserves();
            uint256 lastTs = twapTsArr[i];
            if (ts > lastTs && cum >= twapCumArr[i]) {
                uint256 dt = ts - lastTs;
                if (dt >= TWAP_WINDOW) {
                    uint256 dc = cum - twapCumArr[i];
                    if (dc > 0) {
                        twapPriceArr[i] = _twapCalc(i, dc, dt);
                        twapCumArr[i] = cum;
                        twapTsArr[i] = ts;
                        twapUpdatedArr[i] = block.timestamp;
                        if (ts - d7TsArr[i] >= TWAP_MAX_AGE) {
                            d7PriceArr[i] = _twapCalc(i, cum - d7CumArr[i], ts - d7TsArr[i]);
                            d7CumArr[i] = cum;
                            d7TsArr[i] = ts;
                        }
                    }
                }
            }
            unchecked { ++i; }
        }
    }
    /// @notice 任一 TWAP 槽（0=USDT池,1=WBNB池,2=换算池）的价格/累计价/时间戳/刷新时刻
    function twapOf(uint8 i) external view returns (uint256 price, uint256 cum, uint256 ts, uint256 updatedAt) {
        return (twapPriceArr[i], twapCumArr[i], twapTsArr[i], twapUpdatedArr[i]);
    }
    // 兼容旧 ABI 的标量 getter（池0 视图）

    /// @dev 单池价格门：该池 TWAP fresh 且现货价偏离 ≤ PRICE_GATE_BPS(0.2%)，才返回瞬时 YES/LP 汇率供结算钳制；
    ///      否则 ok=false（建仓拒绝 ENoPrice、结算跳过该池）。R2-P1-01：返回值不得作首仓/首锚基准。
    function _spotSafe(uint8 i) internal view returns (uint256 rate) {
        uint256 tw = _poolPrice(i, false);
        if (tw == 0) return 0;
        uint256 spx = _spotP(i);
        if (!_near(tw, spx, PRICE_GATE_BPS)) return 0;
        IPancakePair pr = _pair(i);
        uint256 supply = pr.totalSupply();
        (, uint256 y) = _pairReserves(pr, ((orient >> i) & 1) == 1);
        if (!(supply > 0)) return 0;
        return (y * 1e18) / supply;
    }

    /// @notice 支付用价：max(7 天均价, 当前合格价 priceE18())；7 天均价有效时即使当前价不可用也能保底支付（审计 P2-3）。
    function _payPx() internal returns (uint256 px) {
        uint256 p = _syncPrice();
        uint256 a = _poolPrice(0, true);
        uint256 b = _poolPrice(1, true);
        uint256 d = a > b ? a : b;
        px = d > p ? d : p;
    }
    /// @dev 偿付上限：以实际支付价 px 衡量，金库余额 b 覆盖全部剩余 USD 负债 liab（b*px >= liab）
    ///      才允许兑付（上限为全部余额，单笔请求本身 <= liab/px）；否则视为资不抵债返回 0。
    function _payCap(uint256 px, uint256 liab) internal view returns (uint256 b) {
        b = YES.balanceOf(address(this));
        if (b * px < liab * 1e18) b = 0;
    }

    /// @notice 价格动量系数（bps，10000=100%）
    ///   阶梯式：涨越多发越多；跌越多逐步减少；只有跌超 30% 才降到 30%
    function momentumBps() internal view returns (uint256) {
        if (weeksSettled < 1) return 10_000;               // 首周无历史，按 100%
        // P1-1：基准统一为「上周收盘价」。settle 在 weeksSettled++ 之前调用本函数，
        //       此时 lastWeekPrice 正是上次结算写入的收盘价 = 上周收盘；
        //       结算后 weeksSettled 前移，同一表达式又指向本周收盘，供下周比较。
        uint256 base = lastWeekPrice;
        uint256 cur = priceE18();
        if (base == 0 || cur == 0) return 10_000;
        // P1-2：整数除法向下取整会让「持平」差 1~2 wei，容差内一律视为持平，避免 1 wei 抖动掉档
        uint256 diff = cur >= base ? cur - base : base - cur;
        if (diff <= 2) return 10_000;
        if (cur > base) {
            uint256 up = ((cur - base) * 10_000) / base;   // 涨幅 bps
            if (up >= 4_000) return 13_000;                // 涨 ≥40% → 130%（动量硬顶）
            if (up >= 3_000) return 12_000;                // 涨 30~40% → 120%
            if (up >= 2_000) return 11_500;                // 涨 20~30% → 115%
            if (up >= 1_000) return 11_000;                // 涨 10~20% → 110%
            return 10_000;                                 // 涨 0~10% → 100%
        }
        uint256 down = ((base - cur) * 10_000) / base;     // 跌幅 bps
        if (down >= 3_000) return 4_500;                   // 跌 >30% → 45%
        if (down >= 2_000) return 6_000;                   // 跌 20~30% → 60%
        if (down >= 1_000) return 7_000;                   // 跌 10~20% → 70%
        if (down >= 500)   return 8_000;                   // 跌 5~10% → 80%
        return 10_000;                                     // P1-2：跌 5% 以内 → 100%（删除 90% 悬崖）
    }
    /// @notice 推进 YUSD 释放时钟（按当前速度系数累计"有效秒"）
    function _advanceVestClock() internal {
        uint256 nowTs = block.timestamp;
        if (nowTs > lastVestTs) {
            vestClock = _clockNow();
            lastVestTs = nowTs;
        }
    }
    /// @notice 当前有效时钟（含未落账增量，只读）
    function _clockNow() internal view returns (uint256) {
        if (block.timestamp <= lastVestTs) return vestClock;
        return vestClock + ((block.timestamp - lastVestTs) * vestBps) / 10_000;
    }
    /// @notice 价格冲击上限：按当前池子反推"最多能卖多少 YES 而价格跌幅不超过 IMPACT_BPS"
    ///   一阶近似：卖 Δ 个 YES 的跌幅 ≈ Δ/(池 YES 数量)；取 Δ = Y × IMPACT_BPS / 20000
    function impactCapYes() internal view returns (uint256) {
        // P1-1(c)：用结算快照 capYesSnap，不读现货储备，防闪电贷放大流出上限
        return (capYesSnap * IMPACT_BPS) / 20_000;
    }
    /// @notice 每日释放上限 = min(本周剩余额度÷7 × 价格系数（30%~100%）, 价格冲击上限)
    ///   本周剩余额度 = 池 YES × 2% − 本周已释放；每周结算时重置快照
    function dailyOutflowCap() internal view returns (uint256) {
        uint256 wc = weekCap;          // 结算快照 × 2%，不随现货储备波动
        uint256 used = weekReleased;   // P0-3：_chargeOutflow 已先 _touchCaps（末期按时间周重置）
        uint256 left = used >= wc ? 0 : wc - used;
        uint256 daily = left / 7;
        uint256 m = momentumBps();
        if (m > 13_000) m = 13_000;
        if (m < 3_000) m = 3_000;
        daily = (daily * m) / 10_000;
        uint256 byImpact = impactCapYes();
        return daily < byImpact ? daily : byImpact;
    }
    /// @dev 刷新当日/当周释放窗口（统一由 _chargeOutflow 使用）
    function _touchCaps() internal {
        uint256 dt = block.timestamp >= startTime ? block.timestamp - startTime : 0;
        uint256 d = dt / DAY;
        if (d != outflowDay) { outflowDay = uint64(d); outflowToday = 0; }
        // P0-3：按链上时间周持续重置（结算停滞/预算耗尽时也不能锁死周流出额度）
        uint256 cw = dt / WEEK;
        if (capWeek != cw) { capWeek = uint32(cw); weekReleased = 0; }
    }
    /// @notice 扣减当日/当周释放额度：最多扣到剩余额度为止，返回实际可释放数量（额度为 0 时返回 0，不再 revert）
    function _chargeOutflow(uint256 amt) internal returns (uint256 pay) {
        _touchCaps();
        uint256 cap = dailyOutflowCap();
        uint256 room = outflowToday < cap ? cap - outflowToday : 0;
        uint256 wroom = weekReleased < weekCap ? weekCap - weekReleased : 0;
        if (room > wroom) room = wroom;
        pay = amt < room ? amt : room;
        weekReleased += pay;
        outflowToday += pay;
    }
    /// @notice V6P v2：地址级 1%/天额度按自然日线性解锁（起点 stakeAt 所在日桶；同地址共享）
    /// @dev 每次地址交互先结旧基数已过天数，再改本金，杜绝临时加仓抬高旧账；dd 最多 182 天防溢出
    function _accrueCap(address a) internal {
        uint256 d = block.timestamp >= startTime ? (block.timestamp - startTime) / DAY : 0;
        uint256 last = capDay[a];
        if (d > last) {
            uint256 dd = d - last;
            uint256 capMaxDays = PERSONAL_WEEKS * 7;
            if (dd > capMaxDays) dd = capMaxDays;
            uint256 b = capBase[a];
            if (b > 0) {
                uint256 limit = b * capMaxDays;
                uint256 acc = capAcc[a];
                if (acc < limit) {
                    acc += b * dd;   // P1-3：累计封顶 capBase×182 天；capBase 降后不向下 clamp
                    capAcc[a] = acc < limit ? acc : limit;
                }
            }
        }
        capDay[a] = d;
    }
    /// @dev P1-5：把额度从池级吸收基数摘除（已激活扣 totalCapBase，JIT 扣按周调度表）
    function _capOut(Position storage p, uint256 amt) internal {
        uint32 cw = p.capActWeek;
        if (cw > 0) {
            if (cw <= weeksSettled) totalCapBase -= amt;
            else capAddAtWeek[cw] -= amt;
        }
    }
    /// @notice 金库可用于“新发放”的额度 = YES 余额 − YUSD 已铸 − 已计提未领取。
    ///         预算护栏的唯一口径：总发放（已发 + 已计提未领）永远不得超过金库余额。
    function availEmission() internal view returns (uint256) { return _availAt(priceE18()); }
    function _availAt(uint256 p) internal view returns (uint256) {
        uint256 bal = YES.balanceOf(address(this));
        uint256 liab = totalEsOutstanding + accruedUnclaimed;   // USD 面值
        if (liab == 0) return bal;
        if (p == 0) return 0;
        uint256 need = (liab * 1e18) / p;                        // 当前价格下兑付所需 YES
        return bal > need ? bal - need : 0;
    }

    /// @notice 本周 YES 发放预算 = 月度预算表 monthWeekBudget[weeksSettled / 4]（夹 5）。
    ///   底池深度/TVL 不限制发放额度；唯一约束是金库护栏 budget()（YES 余额 − 已承诺负债）。
    function weeklyEmission() public view returns (uint256) {
        if (block.timestamp < startTime) return 0;
        uint256 m = weeksSettled / 4; if (m > 5) m = 5;      // A 口径：182 天=1 引导周+25 发放周；桶0-4 各4周、桶5 6周，合计 172,000
        uint256 e = monthWeekBudget[m];
        uint256 remain = budget();
        if (e > remain) e = remain;          // 金库护栏（余额 − 已铸负债）
        return e;
    }

    /// @notice 管理员可逐月调整每周排放额（募捐续挖时用），只允许改当前月及以后
    function setMonthWeekBudget(uint256 m, uint256 weeklyAmount) external onlyOwner {
        // P2-9：weeklyEmission/_settleOne 的月份索引夹在 0..5，可写范围与之对齐，避免「写入了永不生效的桶」
        if (!(m <= 5)) revert EBadMonth();
        uint256 cur = weeksSettled / 4; if (cur > 5) cur = 5;
        if (!(m >= cur)) revert EPastMonth();
        monthWeekBudget[m] = weeklyAmount;
        emit MonthBudgetSet(m, weeklyAmount);
    }

    /// @notice V6P：设置程序周数（替换 setPhaseDays）；只能延长（guardian）或 owner 缩短，但不得缩到已有仓位 wExp / 已结算周之前，且 ≤ HARD_MAX_WEEKS
    function setProgramWeeks(uint256 pw) external onlyOwnerOrGuardian {
        if (!(pw >= weeksSettled && pw <= HARD_MAX_WEEKS && pw >= maxWExp)) revert EPhaseRange();
        if (!(pw >= programWeeks || msg.sender == owner)) revert EPhaseRange();
        programWeeks = pw;
    }
    // ---------------- 质押 ----------------
    /// @notice 新增一笔仓位：档位互不影响，同一地址可同时持有自由档/90 天/180 天。
    /// @dev MIN_LP_VALUE 按“单笔”校验；早鸟加成只对地址的第一笔生效。
    function stake(uint256 lpAmount, uint256 lockDays) external returns (uint256 r) {
        bytes memory d = abi.encodeCall(this.stakeIn, (uint8(0), lpAmount, lockDays));
        (bool ok, bytes memory ret) = address(this).delegatecall(d);
        if (!ok) revert EStakeFailed();
        r = abi.decode(ret, (uint256));
    }
    /// @notice 双底池入口：poolId 0=YES/USDT，1=YES/WBNB；其余规则与 stake 完全一致
    function stakeIn(uint8 poolId, uint256 lpAmount, uint256 lockDays) external returns (uint256) {
        return _stake(poolId, lpAmount, lockDays);
    }
    function _stake(uint8 poolId, uint256 lpAmount, uint256 lockDays) internal nonReentrant whenNotPaused whenNotMigrating returns (uint256 posId) {
        if (poolId > 1) revert EBadPool();
        if (!(!excluded[msg.sender])) revert EExcluded();
        if (!(lockDays == 0 || lockDays == LOCK_SHORT_DAYS || lockDays == LOCK_LONG_DAYS)) revert ELockDays();
        if (!(block.timestamp >= startTime)) revert ENotStarted();
        // V6P：个人窗口 wExp=当前周+26 必须完整落在程序期内
        if ((block.timestamp - startTime) / WEEK + PERSONAL_WEEKS > programWeeks) revert EPhaseEnded();
        if (!(budget() >= 1_000_000)) revert EBudgetExhausted();
        if (!(lpAmount > 0)) revert EAmountZero();
        if (!(_syncPrice() > 0)) revert ENoPrice();
        // 审计 P2-4：单池估值价优先该池 TWAP，否则该池现货须在 anchorPrice ±5% 带内
        uint256 p = _poolPrice(poolId, false);
        if (p == 0) p = _inBand(_spotP(poolId));
        if (!(p > 0)) revert ENoPrice();
        {
            IPancakePair pr = _pair(poolId);
            uint256 supply = pr.totalSupply();
            (, uint256 y) = _pairReserves(pr, ((orient >> poolId) & 1) == 1);
            if (!(supply > 0)) revert ENoPrice();
            // 该池 LP 的 USD 价值 = 份额占比 × 池 YES 储备 × 2 × 该池价格
            uint256 val = (lpAmount * (2 * y) * p) / supply / 1e18;
            if (!(val >= MIN_LP_VALUE)) revert ELpTooSmall();   // 按单笔校验
        }
        _accrueCap(msg.sender);   // v2：先按旧基数结算已过天数，再增加新仓基数
        posId = _addPosition(poolId, lpAmount, lockDays, p);
        _unlockOnStake(msg.sender, posId, lpAmount);
    }

    /// @dev 新建仓位并累加聚合值；用内存结构体降低栈深度
    function _addPosition(uint8 poolId, uint256 lpAmount, uint256 lockDays, uint256 p) internal returns (uint256 posId) {
        Position memory np;
        np.tier = lockDays == 0 ? 0 : (lockDays == LOCK_SHORT_DAYS ? 1 : 2);
        np.poolId = poolId;
        // 按 LP 折 YES：只用已存锚 anchorArr（部署时种子/结算±0.2%钳制），不回退瞬时 y/supply（R2-P1-01）
        // 该池 TWAP fresh 时仍强制过 _spotSafe 价格门（现货偏离 ≤0.2%）；TWAP 过期则沿用已存锚（不回退瞬时汇率）
        {
            uint256 rate = anchorArr[poolId];
            if (rate == 0) revert ENoPrice();
                if (!(_poolPrice(poolId, false) == 0 || _spotSafe(poolId) > 0)) revert ENoPrice();
            np.yesAmount = (lpAmount * rate) / 1e18;   // 仅作展示与推广加速参考
            np.capUsd = (((np.yesAmount * p) / 1e18) * 200) / 10_000;   // 单地址日上限美元基数 = YES 侧价值 ×2%（约等于 LP 总价值的 1%，锁定不变）
        }
        if (!(_pair(poolId).transferFrom(msg.sender, address(this), lpAmount))) revert ELpTransferFail();
        totalLpStaked += lpAmount;   // P1-2：记录用户质押 LP 本金
        totalLpPool[poolId] += lpAmount;
        if (!inStakers[msg.sender]) { inStakers[msg.sender] = true; stakers.push(msg.sender); }
        np.weight = _earlyWeight(_tierWeight(np.yesAmount, np.tier), positions[msg.sender].length == 0, msg.sender);
        np.lpAmount = lpAmount;
        np.accEs = accEsPerWeight;
        np.lockUntil = lockDays == 0 ? 0 : uint64(block.timestamp + lockDays * DAY);
        np.stakeAt = uint64(block.timestamp);
        {
            uint32 we = uint32((block.timestamp - startTime) / WEEK) + uint32(PERSONAL_WEEKS);
            np.wExp = we;
            if (we > maxWExp) maxWExp = we;
        }
        np.active = true;
        // JIT：从本合约的下一个结算周起计权（当前周+2），避免结算前一刻质押立即吃满本周
        uint32 sw = uint32((block.timestamp - startTime) / WEEK) + 2;
        np.capActWeek = sw;
        posId = positions[msg.sender].length;
        positions[msg.sender].push(np);
        posStartWeek[msg.sender][posId] = sw;
        wAdd[sw] += np.weight;
        if (sw > wMax) wMax = sw;
        totalWeight += np.weight;
        capBase[msg.sender] += np.capUsd;
        capAddAtWeek[sw] += np.capUsd;   // P1-5：JIT 仓位不立即抬高 totalCapBase，第 sw 周结算才激活
        User storage u = users[msg.sender];
        u.lpAmount  += np.lpAmount;
        u.yesAmount += np.yesAmount;
        u.weight    += np.weight;
        u.accEs      = accEsPerWeight;
        u.tier = np.tier;                                // 展示：最近一次质押档位
        if (np.lockUntil > u.lockUntil) u.lockUntil = np.lockUntil;   // 展示：最近一次锁定时间
        if (u.stakeAt == 0) u.stakeAt = np.stakeAt;
        emit PositionStaked(msg.sender, posId, np.lpAmount, np.yesAmount, np.weight, np.lockUntil, lockDays, np.tier);
    }

    /// @dev 档位基础权重：YES 数量×2，锁仓档乘 1.1/1.3
    function _tierWeight(uint256 yesAmount, uint8 tier) internal pure returns (uint256 w) {
        w = yesAmount * 2;
        if (tier == 1) w = (w * (10_000 + LOCK_BONUS_SHORT_BPS)) / 10_000;
        else if (tier == 2) w = (w * (10_000 + LOCK_BONUS_LONG_BPS)) / 10_000;
    }

    /// @dev 推荐加速：所有新仓/续押均按 Registry 的直推/间推 bps 乘权（溢出保护）
    function _accelWeight(uint256 rw, address who) internal view returns (uint256) {
        uint256 ac = accelBpsOf(who);
        if (ac > 0) {
            uint256 f = 10_000 + ac;
            if (!(rw <= type(uint256).max / f)) revert EBadAmount();
            rw = (rw * f) / 10_000;
        }
        return rw;
    }

    /// @dev 早鸟 1.2× 仅地址首次质押（first=true）且满足窗口/名额时生效，之后不再重复；accel 每次质押/续押均生效
    function _earlyWeight(uint256 rw, bool first, address who) internal returns (uint256) {
        if (first) {
            if (!isEarlyBird[who] && earlyBirdCount < EARLY_LIMIT) {
                isEarlyBird[who] = true; earlyBirdCount++;
            }
            if (isEarlyBird[who]) rw = (rw * EARLY_BOOST_BPS) / 10_000;
        }
        return _accelWeight(rw, who);
    }

    /// @notice 单仓位到期续押（90/180 天），恢复计息；档位与加成保持该仓位原档位
    function renew(uint256 posId, uint256 lockDays) external nonReentrant whenNotPaused whenNotMigrating {
        if (!(!excluded[msg.sender])) revert EExcluded();   // 审计缺口：排除地址不得借续押重新计权
        if (!(budget() >= 1_000_000)) revert EBudgetExhausted();
        if (!(lockDays == LOCK_SHORT_DAYS || lockDays == LOCK_LONG_DAYS)) revert ELockDaysRenew();
        Position storage p = _position(msg.sender, posId);
        if (!(p.lpAmount > 0)) revert ENoStake();
        if (!(p.tier != 0)) revert EFreeTierNoLock();
        if (!(block.timestamp >= p.lockUntil)) revert EStillLocked();
        // V6P：续押不重置 stakeAt/wExp；锁期结束不得越过个人窗口到期（wExp = stakeAt 起 PERSONAL_WEEKS 周）
        if (!(block.timestamp + lockDays * DAY <= uint256(p.stakeAt) + PERSONAL_WEEKS * WEEK)) revert EPhaseEnded();
        _accrueCap(msg.sender);
        _settlePos(msg.sender, posId, p);   // 续押前先结算 pending，禁止重置 accEs 丢账
        // P1-2：被 prune 的仓位（weight==0，但 capUsd 保留）在个人窗口内续押时恢复地址额度并重新计权
        bool pruned = p.weight == 0;
        if (pruned) {
            if (!(p.capUsd > 0)) revert ENoStake();
            capBase[msg.sender] += p.capUsd;
        } else {
            wAdd[posStartWeek[msg.sender][posId]] -= p.weight;
            users[msg.sender].weight -= p.weight;
            totalWeight -= p.weight;
            p.weight = 0;
        }
        p.lockUntil = uint64(block.timestamp + lockDays * DAY);
        p.tier = lockDays == LOCK_SHORT_DAYS ? 1 : 2;
        uint32 sw;
        {
            uint256 rw = _tierWeight(p.yesAmount, p.tier);
            rw = _accelWeight(rw, msg.sender);   // renew：按新档重算 + accel，不再重复早鸟 1.2×
            p.weight = rw;
            users[msg.sender].weight += rw;
            totalWeight += rw;
            sw = uint32((block.timestamp - startTime) / WEEK) + 2;   // JIT：从下一个结算周起计权
            posStartWeek[msg.sender][posId] = sw;
            wAdd[sw] += rw;
            if (sw > wMax) wMax = sw;
        }
        // P1-5：JIT 期未激活的额度调度迁移到新起算周；已激活的留在 totalCapBase 不动
        if (pruned) {
            capAddAtWeek[sw] += p.capUsd;
            p.capActWeek = sw;
        } else if (p.capActWeek > 0 && p.capActWeek > weeksSettled) {
            capAddAtWeek[p.capActWeek] -= p.capUsd;
            capAddAtWeek[sw] += p.capUsd;
            p.capActWeek = sw;
        }
        if (p.lockUntil > users[msg.sender].lockUntil) users[msg.sender].lockUntil = p.lockUntil;
    }

    /// @notice 按仓位撤出 LP：锁仓档锁定期内 revert（白名单 earlyExitAllowed 例外）。
    ///         V6P4：该仓位未领取 YUSD 按撤出比例锁定（不 burn/不作废/不停总额），
    ///         锁定记录基数=本次撤出的 LP 数量；新增质押 LP 按比例解锁。
    // S-04：暂停/迁移期禁止撤出（撤出会 _settlePos 即时付 YES 并 mint Grant，必须止血）
    function withdraw(uint256 posId, uint256 lpAmount) external nonReentrant whenNotPaused {
        // 迁移期冻结操作；finalize 后旧池永久只读 stake/settle/claim，但 LP 本金仍可撤（不结算、不再计提）
        if (migrationMode) revert EState();
        Position storage p = _position(msg.sender, posId);
        if (!(lpAmount > 0 && lpAmount <= p.lpAmount)) revert EBadAmount();
        bool early = p.tier != 0 && block.timestamp < p.lockUntil;
        if (!(!early || earlyExitAllowed[msg.sender])) revert ELocked();
        if (_payPx() == 0) revert ENoPrice();   // R2 P2-01：无价时不得先把即时YES并入Grant再作废

        _accrueCap(msg.sender);
        _settlePos(msg.sender, posId, p);   // 先结算本仓位，避免撤出后丢账
        // bps 向上取整：任何非零撤出至少 1 bps，全撤（x==L）恒为 10000；防止尘埃撤仓 bps=0 绕过锁定
        _lockUnclaimedPos(msg.sender, posId, (lpAmount * 10_000 - 1) / p.lpAmount + 1, lpAmount);
        _shrinkPosition(msg.sender, posId, p, lpAmount);   // 按仓位扣减并同步聚合/推荐业绩
        // P1-5：全部权重撤空后，accEsPerWeight 取整残留的计提永久无人可领，直接清零以解锁 YES/LP 迁移通道
        if (totalWeight == 0) accruedUnclaimed = 0;
        if (!(_pair(p.poolId).transfer(msg.sender, lpAmount))) revert ELpReturnFail();
        emit PosWithdrawn(msg.sender, posId, lpAmount, early);
    }

    /// @dev 按仓位比例扣减本金/额度/权重，并回写聚合与推荐业绩
    ///      修复 2026-12-14：全撤时按剩余权重全额扣减（不再走比例整除），保证 totalWeight / u.weight /
    ///      wAdd[startWeek] 三者始终等于活跃仓位的权重之和；wAdd 扣减不足直接 revert，杜绝静默漂移。
    function _shrinkPosition(address a, uint256 posId, Position storage p, uint256 lpAmount) internal {
        uint256 yesPortion = (p.yesAmount * lpAmount) / p.lpAmount;
        uint256 capPortion = (p.capUsd * lpAmount) / p.lpAmount;
        uint256 wCut = (p.weight * lpAmount) / p.lpAmount;   // 全撤时整除精确等于 p.weight
        if (wCut > 0) wAdd[posStartWeek[a][posId]] -= wCut;  // checked 减法：不足即回滚，杜绝静默漂移
        p.lpAmount -= lpAmount;
        totalLpStaked -= lpAmount;   // P1-2：同步扣减质押 LP 本金
        totalLpPool[p.poolId] -= lpAmount;
        p.yesAmount -= yesPortion;
        if (capPortion > 0) {
            if (p.weight > 0) capBase[a] -= capPortion;   // P1-2：prune 后的仓位不在 capBase 中
            _capOut(p, capPortion);
        }
        p.capUsd -= capPortion;
        p.weight -= wCut;
        p.accEs = accEsPerWeight;
        if (p.lpAmount == 0) p.active = false;   // 全撤：权重已精确归零；历史 Grant 仍可按 posId 领取

        User storage u = users[msg.sender];
        u.lpAmount -= lpAmount;
        u.yesAmount -= yesPortion;
        u.weight -= wCut;
        u.accEs = accEsPerWeight;
        totalWeight -= wCut;
    }


    /// @dev P1-4/P2-2：清理到期仓位（锁到期或个人窗口到期），按地址内仓位游标扫描；
    ///      外层最多 20 地址、总 processed 最多 40；地址扫完才推进 pruneCursor 并归零地址游标。
    function _pruneExpired() internal {
        uint256 processed;
        for (uint256 addrN; addrN < 20 && pruneCursor < stakers.length && processed < 40; ) {
            address a = stakers[pruneCursor];
            Position[] storage ps = positions[a];
            uint256 j = prunePosCursor[a];
            while (j < ps.length && processed < 40) {
                processed++;
                Position storage pp = ps[j];
                if (pp.weight > 0 &&
                    ((pp.tier != 0 && block.timestamp >= pp.lockUntil) ||
                     block.timestamp >= uint256(pp.stakeAt) + PERSONAL_WEEKS * WEEK)) {
                    _settlePos(a, j, pp);   // 先按个人窗口封顶结算 pending，再清权重
                    uint256 ow = pp.weight;
                    if (weeksSettled >= pp.wExp) {
                        uint256 cap = accAtWeek[pp.wExp];
                        if (accEsPerWeight > cap) {
                            uint256 over = (ow * (accEsPerWeight - cap)) / 1e18;
                            if (over > 0) {
                                _consumeAccrual(over);
                                voidedUsd += over;
                            }
                        }
                    }
                    uint32 sw = posStartWeek[a][j];
                    wAdd[sw] -= ow;   // F8：checked 减法，杜绝静默漂移
                    totalWeight -= ow;
                    users[a].weight -= ow;
                    pp.weight = 0;
                    uint256 pc = pp.capUsd;
                    capBase[a] -= pc;
                    _capOut(pp, pc);
                    pp.capActWeek = 0;
                    // P1-2：保留 pp.capUsd，窗口内 renew 可恢复；到期后 renew revert
                }
                unchecked { ++j; }
            }
            prunePosCursor[a] = j;
            if (j >= ps.length) {
                prunePosCursor[a] = 0;
                pruneCursor++;
                if (pruneCursor >= stakers.length) pruneCursor = 0;
            } else {
                break;   // 本地址未扫完（processed==40），下轮从游标继续
            }
            unchecked { ++addrN; }
        }
    }

    /// @notice P2-2：期末/任意时刻清理到期仓位权重与 capBase（不推进周、不新增周预算）；任何人可调
    function sweepExpired() external nonReentrant whenNotPaused whenNotMigrating {
        _pruneExpired();
    }

    // ---------------- 结算（每周一次，任何人可调）----------------
    /// @notice 结算：从当前已结算周开始逐周补发，直到追上链上时间（单笔最多补 52 周，其余留给下次）
    function settle() external nonReentrant whenNotPaused whenNotMigrating {
        if (!(block.timestamp >= startTime)) revert ENotStarted();
        // 先在同一次调用内更新 TWAP；结算与领取统一用 _payPx()（max(近7天均价, 当前合格价)），无价则 revert
        _updateTwap();   // 先落地 TWAP（完整窗口），再取结算块开始时的储备价
        uint256 upx = _payPx();   // P2-A：结算与领取同口径 = max(7 天均价, 当前合格价)；两者皆无则 ENoPrice
        if (!(upx > 0)) revert ENoPrice();
        // P1：预算耗尽不整笔 revert（不烧周计数、不卡用户操作）；保留已结算周，后续补预算再续
        if (!(budget() >= 1_000_000)) return;
        // 逐池按 ±0.2% 钳制更新已存 LP 汇率锚；只对 TWAP fresh 且现货偏离≤0.2% 的池采样，
        // 否则跳过该池；锚点为 0（零供应部署）永不从瞬时 y/supply 初始化（R2-P1-01）
        for (uint256 i; i < 2; ) {
            uint256 sp = _spotSafe(uint8(i));
            uint256 px = anchorArr[i];
                if (sp > 0 && px > 0) {
                uint256 gate = (px * PRICE_GATE_BPS) / 10_000;
                if (sp > px + gate) { sp = px + gate; emit PriceClamped(px, sp, true); }
                else if (sp + gate < px) { sp = px - gate; emit PriceClamped(px, sp, false); }
                anchorArr[i] = sp;
            }
            unchecked { ++i; }
        }
        uint256 target = (block.timestamp - startTime) / WEEK;
        uint256 maxW = programWeeks;
        if (target > maxW) target = maxW;                 // 周期上限：programWeeks
        if (!(weeksSettled < target)) revert ENothingToSettle();
        if (totalWeight == 0) revert ENothingToSettle();   // 无人质押：不烧周，等有人再结算
        _advanceVestClock();
        uint256 n;
        {
            // F4：只在循环前做一次「窗口后缀权重和」，之后逐周增量维护 tw，避免 O(wMax−ws)×周数 的双重遍历
            uint32 lim = uint32(programWeeks + 1);
            if (wMax < lim) lim = wMax;
            uint256 fut;
            for (uint32 s = uint32(weeksSettled) + 2; s <= lim; ) {
                fut += wAdd[s];
                unchecked { ++s; }
            }
            uint256 tw = totalWeight > fut ? totalWeight - fut : 0;
            while (weeksSettled < target) {
                uint32 w = uint32(weeksSettled + 1);
                // F1/P0-1：目标周及之前无任何生效权重（权重全排在窗口之后）时宁可 revert，也绝不烧周日历
                if (tw == 0 && w == target && lim > w) revert EWeightOutsideWindow();
                if (!_settleOne(w, upx, tw)) break;                       // 预算/周预算为零：该周不烧，留给下次
                if (++n >= 52) break;                          // 单笔交易最多补 52 周，防 gas 爆炸
                uint32 nx = uint32(weeksSettled + 1);
                if (nx <= lim) tw += wAdd[nx];                 // tw(w+1) = tw(w) + wAdd[w+1]
            }
        }
        if (n == 0) revert ENothingToSettle();
        {
            // P1-1(c)：结算后更新流出上限快照（单次涨幅最多 +10%，防空窗/闪电贷操纵快照）
            (, uint256 yNow) = reserves();
            uint256 old = capYesSnap;
            uint256 capUp = old + old / 10;
            if (yNow > capUp) yNow = capUp;
            capYesSnap = yNow;
            weekCap = (yNow * WEEK_CAP_BPS) / 10_000;
        }
        _pruneExpired();
    }

    /// @dev 结算单周：记录本周价格、推进周计数、按预算表发本周额度。
    ///      V6P v2：每周只记 addUsd=min(周预算×px, 7×totalCapBase) 的可吸收部分；
    ///      未吸收部分留在 budget() 不占负债；可吸收额低于 1e6 分子时不推进周（不烧周）。
    function _settleOne(uint32 w, uint256 px, uint256 tw) internal returns (bool) {
        uint256 baseW = weeklyEmission();
        if (baseW < 1_000_000) return false;                 // F1 第二路径：本周预算为 0 时不推进周计数
        uint256 mom = momentumBps();                          // 仅用于 YUSD 释放速度系数，不影响发放额度
        uint256 add = tw == 0 ? 0 : baseW;                    // N-04：权重清空后仍推进周计数
        if (add > 0) {
            // 月度累计上限：本月预算总额 × 130%；桶 0-4 各 4 周，桶 5 覆盖 ws20 之后（按实际周数）
            uint256 mIdx = weeksSettled / 4;
            if (mIdx > 5) mIdx = 5;
            if (mIdx != curMonth) { curMonth = uint32(mIdx); monthReleased = 0; }
            uint256 weeksInBucket = mIdx < 5 ? 4 : (programWeeks > 20 ? programWeeks - 20 : 0);
            uint256 mCap = (monthWeekBudget[mIdx] * weeksInBucket * MAX_WEEK_OVER_BPS) / 10_000;
            uint256 mRoom = monthReleased < mCap ? mCap - monthReleased : 0;
            if (add > mRoom) add = mRoom;
            if (add > 0) {
                uint256 budgetUsd = (add * px) / 1e18;
                uint256 roomUsd = (totalCapBase + capAddAtWeek[w]) * 7;   // P1-5：含本周将激活的 JIT 额度
                uint256 addUsd = budgetUsd < roomUsd ? budgetUsd : roomUsd;
                if (addUsd < 1_000_000) return false;        // 无可吸收额：不记账不烧周
                uint256 addYes = (addUsd * 1e18) / px;       // 实际记入预算的 YES 数（向下取整）
                // 金库校验：与领取同口径（_payCap），余额按支付价折算须覆盖「YUSD 美元负债 + 本次新增 USD 负债」
                if (_payCap(px, totalEsOutstanding + accruedUnclaimed + addUsd) == 0) revert ETreasury();
                // 分母严格用「本周实际加权质押量」tw（= totalWeight − 该周之后才起算的 wAdd）
                uint256 inc = (addUsd * 1e18) / tw;          // 每单位权重应分得的 USD（1e18 定标）
                accEsPerWeight += inc;
                uint256 backUsd = (inc * tw) / 1e18;         // 回算：向下取整，故恒 ≤ addUsd
                // S-02：整数除法误差上界 = tw/1e18（+1 兜底），大池不再用小额绝对容差 1e6 误判
                uint256 dust = tw / 1e18 + 1;
                if (backUsd + dust < addUsd) revert ESettleImbalance();
                emitted += addYes;                           // YES 预算口径（只记实记部分）
                emittedUsd += backUsd;                       // USD 负债口径（与 pending / YUSD 同口径）
                accruedUnclaimed += backUsd;                 // 计入「已计提未领取」，与仓位可领额严格同源
                monthReleased += addYes;                     // 月度累计（YES 口径）
            }
        }
        weeksSettled++;
        {
            uint256 capIn = capAddAtWeek[w];
            if (capIn > 0) { totalCapBase += capIn; capAddAtWeek[w] = 0; }   // P1-5：第 w 周起仓位额度进入计权池基数
        }
        lastWeekPrice = px;
        accAtWeek[weeksSettled] = accEsPerWeight;   // V6P：数组长度 HARD_MAX_WEEKS+2，weeksSettled ≤ programWeeks ≤ HARD_MAX_WEEKS
        // 发放与 vest 复用同一个 momentum 值 → 同一周内 mUsed 与 vestBps 必然同源同值
        vestBps = mom < 5_000 ? 5_000 : (mom > 13_000 ? 13_000 : mom);
        capWeek = uint32(weeksSettled);
        weekReleased = 0;
        return true;
    }

    /// @notice 单仓位在本地址当前额度内实际可领取的份额。
    /// @dev v2：地址账本线性解锁 capAcc；同地址多仓依次领取累计 = min(Σ pending, 可用额度)，
    ///      不再有自然周覆盖/开窗或 90 天累积漏洞。
    function _posCapShare(address account, uint256 pending) internal returns (uint256 share) {
        uint256 cap = capAcc[account];
        share = pending < cap ? pending : cap;
        capAcc[account] = cap - share;
    }

    /// @notice 结算单个仓位：pending = weight × (accEsPerWeight − pos.accEs) / 1e18，
    ///         按该仓位 tier 的即时比例拆成即时 YES + YUSD，YUSD 生成归属该仓位的 Grant。
    function _settlePos(address account, uint256 posId, Position storage p) internal {
        _accrueCap(account);   // v2：先按旧基数结算已过天数（后续 _posCapShare 共享该额度）
        uint256 sw = posStartWeek[account][posId];
        uint256 base = sw > 0 && sw <= HARD_MAX_WEEKS ? accAtWeek[sw - 1] : 0;
        uint256 from = p.accEs > base ? p.accEs : base;
        uint256 capEnd = accEsPerWeight;
        if (weeksSettled >= p.wExp) {
            capEnd = accAtWeek[p.wExp];
        }
        if (capEnd <= from) return;
        uint256 delta = capEnd - from;
        p.accEs = capEnd;
        uint256 pending = (p.weight * delta) / 1e18;
        if (p.weight == 0 || excluded[account]) { _consumeAccrual(pending); return; }
        {
            uint256 capShare = _posCapShare(account, pending);
            _consumeAccrual(pending);
            if (pending > capShare) {
                // F7：消费完整应计（截断额既不入账、也不留负债），被截断额记 voidedUsd 便于对账
                voidedUsd += pending - capShare;   // F7：截断额单独记账（P3 事件因体积省略）
                pending = capShare;
            }
        }
        if (pending == 0) return;

        users[account].totalEs += pending;
        p.totalEs += pending;
        (uint256 instantUsd, uint256 payYes) = _instantOf(p, pending);   // 即时部分消耗的 USD 面值
        if (instantUsd > 0) {
            if (!(YES.transfer(account, payYes))) revert EInstantFail();
        }
        uint256 vest = pending - instantUsd;
        emit PosClaimEs(account, posId, instantUsd, vest);
        if (vest > 0) _pushGrant(account, posId, vest);
    }

    /// @dev 即时发放部分：档位比例（自由档 20% / 锁仓档 40%）只从刚获批的 share 内拆，
    ///      不再走单地址每日额度（1%/天硬顶已在 _posCapShare 统一扣减）；池级流出安全阀保留。
    function _instantOf(Position storage p, uint256 pending) internal returns (uint256, uint256) {
        uint256 bps = p.tier == 0 ? INSTANT_BPS_FREE : INSTANT_BPS;
        if (block.timestamp < uint256(p.stakeAt) + MIN_INSTANT_AGE_DAYS * DAY) bps = 0;  // 防刷：新仓位首日只发 YUSD
        uint256 wantUsd = (pending * bps) / 10_000;
        if (wantUsd == 0) return (0, 0);
        uint256 px = _payPx();
        if (px == 0) return (0, 0);
        uint256 want = (wantUsd * 1e18) / px;            // 应付 YES
        {
            // P1-1：偿付检查——金库按支付价仍覆盖全部剩余 USD 负债
            uint256 cap = _payCap(px, totalEsOutstanding + accruedUnclaimed + pending);
            if (want > cap) want = cap;
        }
        uint256 room = _chargeOutflow(want);             // 全池剩余流出空间夹紧
        return ((room * px) / 1e18, room);               // 实际消耗的 USD 面值与实付 YES
    }

    /// @dev YUSD 铸造并生成归属该仓位的 Grant（释放时钟从当前时刻起算）
    ///      USD 口径：按建 Grant 时的实时价格锁定 usdValue，之后每日释放固定 USD、按领取时价格折 YES。
    function _pushGrant(address account, uint256 posId, uint256 usd) internal {
        esYES.mint(account, usd);                        // YUSD：1e18 = 1 美元面值
        totalEsOutstanding += usd;
        grants[account].push(Grant({
            ts: 0, amt: uint192(usd), claimed: 0,
            clockAt: _clockNow(), posId: posId
        }));
    }

    /// @dev 消费“已计提未领取”额度；被周上限截断的部分也一并核销（永不再发放）
    ///      P1-5：整数除法必然留下 1~2 wei 余数；核销到只剩 ≤2 wei 时直接归零，避免永久灰尘锁死救援通道。
    function _consumeAccrual(uint256 amt) internal {
        if (amt == 0) return;
        if (amt + 2 >= accruedUnclaimed) accruedUnclaimed = 0;
        else accruedUnclaimed -= amt;
    }

    // ---------------- 领取 ----------------
    /// @notice V9：只有仍有 LP 本金的仓位才能领取；全部撤出的仓位禁止 claimEs/claimYes。
    /// @notice 领取指定仓位的待结算收益：先 _accrueCap 解锁额度，再只结算该仓位。
    function claimEs(uint256 posId) external nonReentrant whenNotPaused whenNotMigrating {
        Position storage p = _position(msg.sender, posId);
        if (p.lpAmount == 0) revert ENoStake();   // 已全部撤出的仓位不能再领
        if (_payPx() == 0) revert ENoPrice();   // 无支付价（含 7 天均价保底）时不得把 pending 静默截 0 核销
        _settlePos(msg.sender, posId, p);
    }

    /// @notice 单条 Grant 在给定时钟下「累计应释放」的 USD 面值（YUSD）
    function _linear(uint256 amt, uint256 el) internal pure returns (uint256) {
        return el >= VEST_DAYS * DAY ? amt : (amt * el) / (VEST_DAYS * DAY);
    }
    function _vestedTotal(Grant storage g, uint256 clk) internal view returns (uint256) {
        if (clk <= g.clockAt) return 0;
        return _linear(uint256(g.amt), clk - g.clockAt);
    }

    /// @notice 单条 Grant 尚未领取的已释放 USD 面值
    function _vestedAmt(Grant storage g, uint256 clk) internal view returns (uint256) {
        if (g.ts != 0 || g.claimed >= g.amt) return 0;
        uint256 v = _vestedTotal(g, clk);
        return v > g.claimed ? v - g.claimed : 0;
    }

    /// @notice 指定仓位名下已成熟（可领取）的 YUSD 数量
    function vestedOfPos(address account, uint256 posId) internal view returns (uint256 total) {
        uint256 clk = _clockNow();
        Grant[] storage gs = grants[account];
        for (uint256 i = 0; i < gs.length; ) {
            if (gs[i].posId == posId) total += _vestedAmt(gs[i], clk);
            unchecked { ++i; }
        }
    }

    /// @dev 统一兑付：payYes 过全池周/日流出上限；payUsd 向下取整，payUsd>0 才 burn+转账（杜绝 0 USD 白转 YES）
    function _redeem(address a, uint256 posId, uint256 usd, bool mig) internal returns (uint256 payUsd) {
        uint256 px = _payPx();   // P1-1：按 max(7天均价, 当前价) 兑换，并按支付价校验偿付
        if (px == 0) revert ENoPrice();
        uint256 yesWant = (usd * 1e18) / px;
        {
            // P1-1：偿付检查——金库按支付价覆盖全部剩余 USD 负债
            uint256 cap = _payCap(px, accruedUnclaimed + totalEsOutstanding);
            if (yesWant > cap) { yesWant = cap; usd = (cap * px) / 1e18; }
        }
        uint256 payYes = _chargeOutflow(yesWant);
        if (payYes == 0) return 0;
        payUsd = payYes == yesWant ? usd : (payYes * px) / 1e18;
        if (payUsd == 0) return 0;
        if (!mig) _markClaimed(a, posId, payUsd);
        if (mig) {
            uint256 left = migratedInUsd[a] - payUsd;
            if (left <= 2) {
                // 迁移尘埃：把 <=2 wei 负债清零并 burn 掉，彻底解除正常 claimYes 劫持
                if (left > 0) {
                    esYES.burn(a, left);
                    totalEsOutstanding -= left;
                }
                migratedInUsd[a] = 0;
            } else {
                migratedInUsd[a] = left;
            }
        }
        esYES.burn(a, payUsd);       // burn USD 面值（与 payUsd 严格守恒）
        totalEsOutstanding -= payUsd;
        if (!(YES.transfer(a, payYes))) revert EYesTransferFail();
        emit PosClaimYes(a, posId, payYes);
    }

    /// @notice 只释放指定仓位名下已成熟的 YUSD；迁移负债（posId=max，或无仓位时传 0）同样走 360 天 vest+F10
    function claimYes(uint256 posId) external nonReentrant whenNotPaused whenNotMigrating {
        _accrueCap(msg.sender);   // v2：先解锁截至当前自然日的地址额度
        bool mig;
        uint256 usd;
        {
            if (migratedInUsd[msg.sender] > 0 && (posId == type(uint256).max || positions[msg.sender].length == 0)) {
                _advanceVestClock();
                uint256 total = migratedTotalIn[msg.sender];
        uint256 vested = _linear(total, vestClock - migratedStartClock[msg.sender]);
                uint256 paid = total - migratedInUsd[msg.sender];
                uint256 musd = vested > paid ? vested - paid : 0;
                if (!(musd > 0)) revert ENothingReleased();
                // v2：迁移负债同走地址时间加权额度（capBase 自迁移起 2%/日，不加入 totalCapBase）
                uint256 cap = capAcc[msg.sender];
                usd = musd < cap ? musd : cap;
                if (usd == 0) return;
                posId = type(uint256).max;
                mig = true;
            } else {
                Position storage p = _position(msg.sender, posId);
                if (p.lpAmount == 0) revert ENoStake();   // 已全部撤出的仓位不能再领
                _advanceVestClock();
                usd = vestedOfPos(msg.sender, posId);
                if (!(usd > 0)) revert ENothingReleased();
            }
        }
        uint256 paidNow = _redeem(msg.sender, posId, usd, mig);
        if (mig) capAcc[msg.sender] -= paidNow;
    }

    /// @dev 按仓位名下 Grant 的到期顺序登记本次已领 USD 面值
    function _markClaimed(address account, uint256 posId, uint256 usd) internal {
        uint256 clk = vestClock;
        Grant[] storage gs = grants[account];
        uint256 left = usd;
        for (uint256 i = 0; i < gs.length && left > 0; ) {
            Grant storage g = gs[i];
            if (g.posId == posId) {
                uint256 take = _vestedAmt(g, clk);
                if (take > 0) {
                    if (take > left) take = left;
                    g.claimed += uint192(take);
                    left -= take;
                }
            }
            unchecked { ++i; }
        }
    }

    /// @dev V6P4：把该仓位未领取 YUSD 按 bps 比例从原 Grant 拆入锁定 Grant（冻结有效时钟 elapsed）。
    ///      锁定 Grant 用 g.ts = lockId（>0）标记，clockAt 存冻结 elapsed；原 Grant 保留剩余未领并继续原曲线。
    function _lockUnclaimedPos(address account, uint256 posId, uint256 bps, uint256 lpWithdrawn) internal {
        Grant[] storage gs = grants[account];
        uint256 n = gs.length;
        uint256 bk;
        for (uint256 i; i < n; ) {
            Grant storage g = gs[i];
            if (g.posId == posId && g.ts != 0) { bk = i + 1; break; }
            unchecked { ++i; }
        }
        uint256 clk = _clockNow();
        bool created;
        for (uint256 i; i < n; ) {
            Grant storage g = gs[i];
            if (g.posId == posId && g.ts == 0 && g.claimed < g.amt) {
                uint256 A = g.amt;
                uint256 C = g.claimed;
                uint256 un = A - C;
                uint256 cl = (C * bps) / 10_000;
                // 锁定未领份额向上取整（bps>=1 且 un>0 时至少锁 1），同时保持 A/C 总量守恒、活跃 Grant 不超领
                uint256 al = cl + (un * bps + 9_999) / 10_000;
                uint256 el = clk > g.clockAt ? clk - g.clockAt : 0;
        if (el > VEST_DAYS * DAY) el = VEST_DAYS * DAY;
                g.amt = uint192(A - al);
                g.claimed = uint192(C - cl);
                if (bk != 0 && (el > gs[bk - 1].clockAt ? el - gs[bk - 1].clockAt : gs[bk - 1].clockAt - el) <= 3600) {
                    Grant storage b = gs[bk - 1];
                    b.amt = uint192(b.amt + al);
                    b.claimed = uint192(b.claimed + cl);
                } else {
            gs.push(Grant({ ts: 1, amt: uint192(al), claimed: uint192(cl), clockAt: el, posId: posId }));
                }
                created = true;
            }
            unchecked { ++i; }
        }
        if (created) locks[account] += lpWithdrawn;
    }

    /// @dev V6P4：新增质押 LP 按锁定记录顺序解锁。每条记录剩余基数 b，本次可用 left：
    ///      x=min(left,b)，对该 lockId 下每个锁定 Grant 按 x/b 比例拆分；解锁份额挂到 newPosId，
    ///      clockAt = 当前有效时钟 - 冻结 elapsed（从暂停点续走剩余时长）。
    function _unlockOnStake(address account, uint256 newPosId, uint256 lpAdded) internal {
        uint256 b = locks[account];
        if (b == 0) return;
        uint256 x = lpAdded < b ? lpAdded : b;
        locks[account] = b - x;
        uint256 clk = _clockNow();
        Grant[] storage gs = grants[account];
        uint256 n = gs.length;
        for (uint256 j; j < n; ) {
            Grant storage g = gs[j];
            if (g.ts == 1) {
                uint256 A = g.amt;
                uint256 C = g.claimed;
                uint256 au = (A * x) / b;
                uint256 cu = (C * x) / b;
                uint256 el = g.clockAt;
                g.amt = uint192(A - au);
                g.claimed = uint192(C - cu);
                if (au > cu) {
            gs.push(Grant({ ts: 0, amt: uint192(au), claimed: uint192(cu), clockAt: clk - el, posId: newPosId }));
                }
                if (x == b) g.ts = 0;
            }
            unchecked { ++j; }
        }
    }

    // ---------------- 组合视图 ----------------
    function _position(address a, uint256 posId) internal view returns (Position storage p) {
        if (!(posId < positions[a].length)) revert ENoPosition();
        return positions[a][posId];
    }

    /// @notice 单仓位毛待领 YUSD（未套用地址周上限，便于前端展示；实际领取按仓位份额封顶）
    function pendingEsPos(address account, uint256 posId) public view returns (uint256) {
        if (posId >= positions[account].length) return 0;
        Position storage p = positions[account][posId];
        if (p.weight == 0) return 0;
        uint256 sw = posStartWeek[account][posId];
        uint256 base = sw > 0 && sw <= HARD_MAX_WEEKS ? accAtWeek[sw - 1] : 0;
        uint256 from = p.accEs > base ? p.accEs : base;
        uint256 acc = accEsPerWeight;
        if (weeksSettled >= p.wExp) acc = accAtWeek[p.wExp];
        uint256 delta = acc > from ? acc - from : 0;
        return (p.weight * delta) / 1e18;
    }

    /// @notice 前端聚合读数（/lptest 页面按 6 元组解码，保持与 V9CT3 相同顺序）

    /// @notice V6 移除推荐加速链路（避免平台签名信任面），加速系数恒为 0；仅保留前端 ABI 兼容
}
