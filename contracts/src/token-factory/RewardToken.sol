// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";

/**
 * @title RewardToken — ERC-20 with Reflection/Dividend + Vesting
 * @author Xman Studio
 * @notice Phase 2 — Reward token ที่แจก reward ให้ holders อัตโนมัติ
 *
 * Reward Types:
 *   0 = reflection  — แจกจาก fee ให้ holders ตามสัดส่วน (SafeMoon-style)
 *   1 = dividend     — เก็บ fee เข้า pool, holders claim เอง
 *   2 = staking      — เก็บ fee เข้า pool, ต้อง stake ก่อนถึง claim ได้
 *
 * Vesting: cliff + linear release สำหรับ lock tokens
 *
 * Deployed on TPIX Chain (ID: 4289) — Gas FREE
 */
contract RewardToken is ERC20, Ownable, Pausable {

    // ═══════════════════════════════════════════
    //  CONFIG
    // ═══════════════════════════════════════════

    uint8 private immutable _decimals;
    bool public immutable isPausable;
    bool public immutable isBlacklistEnabled;
    bool public immutable isMintable;
    bool public immutable isBurnable;

    /// @notice Reward type: 0=reflection, 1=dividend, 2=staking
    uint8 public immutable rewardType;

    /// @notice Reward rate per transfer (basis points)
    uint16 public immutable rewardRateBps;

    /// @notice Minimum hold amount to receive rewards
    uint256 public immutable minHoldForReward;

    /// @notice Vesting cliff duration (seconds, 0 = no vesting)
    uint256 public immutable vestingCliff;

    /// @notice Vesting total duration (seconds, 0 = no vesting)
    uint256 public immutable vestingDuration;

    // ═══════════════════════════════════════════
    //  REFLECTION STATE
    // ═══════════════════════════════════════════
    //
    // 🐞 บั๊กเดิม (แก้แล้ว): โค้ดชุดนี้เคยทำบัญชีคู่ขนาน rOwned/rTotal แบบ SafeMoon
    // ไว้ข้าง ๆ บัญชี _balances ของ ERC20 แต่ **ไม่มีจุดไหนอัปเดต _rOwned เลย**
    // ตอนโอน (_update เรียกแต่ super._update ซึ่งแตะ _balances อย่างเดียว)
    // ส่วน balanceOf() กลับไปอ่านจาก _rOwned
    //
    // ผลคือเหรียญชนิด reflection ที่ผู้ใช้สร้าง **โอนแล้วปลายทางได้ 0 ตลอดกาล**
    // ต้นทางก็เห็นยอดตัวเองเท่าเดิมไม่มีวันลด — เหรียญขยับไม่ได้ทั้งใบ
    // ไม่เคยมีใครจับได้เพราะสัญญาชุดนี้อยู่นอก paths.sources ของ hardhat
    // จึงไม่เคยถูกคอมไพล์และไม่เคยมีเทสต์
    //
    // กลไก reflection ตัวจริงที่ _update ทำอยู่แล้วคือ **เผาค่าธรรมเนียมทุกการโอน**
    // ซัพพลายลด สัดส่วนที่ผู้ถือแต่ละคนถืออยู่จึงเพิ่มขึ้นเอง — ใช้ได้จริงและตรงไปตรงมา
    // จึงตัดบัญชีคู่ขนานทิ้ง ให้ยอดคงเหลือยึด _balances ของ ERC20 ที่เดียว

    uint256 private _tFeeTotal;

    // ═══════════════════════════════════════════
    //  DIVIDEND STATE
    // ═══════════════════════════════════════════

    /// @notice Total dividends accumulated
    uint256 public totalDividends;

    /// @notice Magnitude for precision
    /// @dev 1e36 (ไม่ใช่ 2**128) และซัพพลายไม่เกิน MAX_SUPPLY — dividendPerShare โตอย่างเดียว
    ///      ถ้าตัวคูณใหญ่เกิน dividendPerShare × ยอดโอน จะชนเพดาน int256 แล้วทุกการโอน revert ถาวร
    ///      ที่ 1e36 + ซัพพลาย ≤ 1e33 ต้องโอนทั้งซัพพลายราว 2×10^8 รอบก่อนจะถึงเพดาน
    uint256 private constant MAGNITUDE = 1e36;

    /// @notice ซัพพลายสูงสุด (หน่วยเล็กสุด) ของโหมดปันผล (type 1/2) — 1e33 = 10^15 เหรียญที่ 18 ทศนิยม
    uint256 public constant MAX_SUPPLY = 1e33;

    /// @notice ไม่ปล่อยให้ผู้มีสิทธิ์รับปันผลเหลือน้อยกว่า 1/1000 ของซัพพลาย
    ///         (กองปันผลกินซัพพลายเกือบหมด) — ส่วนแบ่งต่อเหรียญจะพุ่งจนเลขล้น จึงพักไว้แจกรอบหน้า
    uint256 private constant MIN_ELIGIBLE_DIVISOR = 1000;

    /// @notice ค่าธรรมเนียมที่ยังแจกไม่ได้ (ไม่มีผู้มีสิทธิ์ตอนนั้น) ทบไปแจกรอบถัดไป
    uint256 public undistributedDividends;

    /// @notice Dividend per share (scaled by MAGNITUDE)
    uint256 public dividendPerShare;

    /// @notice Dividend correction per address
    mapping(address => int256) private dividendCorrection;

    /// @notice Withdrawn dividends per address
    mapping(address => uint256) public withdrawnDividends;

    // ═══════════════════════════════════════════
    //  COMMON STATE
    // ═══════════════════════════════════════════

    mapping(address => bool) public blacklisted;
    mapping(address => bool) public isExcludedFromFee;

    // Vesting
    struct VestingSchedule {
        uint256 totalAmount;
        uint256 released;
        uint256 startTime;
    }
    mapping(address => VestingSchedule) public vestingSchedules;

    // ═══════════════════════════════════════════
    //  EVENTS
    // ═══════════════════════════════════════════

    event RewardDistributed(uint256 amount);
    event DividendClaimed(address indexed account, uint256 amount);
    event VestingCreated(address indexed beneficiary, uint256 amount, uint256 startTime);
    event VestingReleased(address indexed beneficiary, uint256 amount);
    event Blacklisted(address indexed account, bool status);

    // ═══════════════════════════════════════════
    //  CONSTRUCTOR
    // ═══════════════════════════════════════════

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        uint256 totalSupply_,
        address owner_,
        bool mintable_,
        bool burnable_,
        bool pausable_,
        bool blacklistEnabled_,
        uint8 rewardType_,
        uint16 rewardRateBps_,
        uint256 minHoldForReward_,
        uint256 vestingCliff_,
        uint256 vestingDuration_
    ) ERC20(name_, symbol_) Ownable(owner_) {
        require(rewardType_ <= 2, "RT: invalid reward type");
        require(rewardRateBps_ <= 2500, "RT: reward rate > 25%");
        require(vestingDuration_ == 0 || vestingDuration_ >= vestingCliff_, "RT: duration < cliff");

        require(decimals_ <= 18, "RT: decimals > 18");
        // เพดานนี้กันบัญชีปันผลล้นเท่านั้น — reflection (type 0) ไม่มีบัญชีปันผล จึงไม่จำกัด
        require(rewardType_ == 0 || totalSupply_ <= MAX_SUPPLY, "RT: supply too large");
        _decimals = decimals_;
        isMintable = mintable_;
        isBurnable = burnable_;
        isPausable = pausable_;
        isBlacklistEnabled = blacklistEnabled_;
        rewardType = rewardType_;
        rewardRateBps = rewardRateBps_;
        minHoldForReward = minHoldForReward_;
        vestingCliff = vestingCliff_;
        vestingDuration = vestingDuration_;

        // Exclude owner & contract from fees
        isExcludedFromFee[owner_] = true;
        isExcludedFromFee[address(this)] = true;

        if (totalSupply_ > 0) {
            _mint(owner_, totalSupply_);
        }
    }

    // ═══════════════════════════════════════════
    //  ERC-20 OVERRIDES
    // ═══════════════════════════════════════════

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function _update(
        address from,
        address to,
        uint256 value
    ) internal override {
        // Mint/burn: skip all checks
        if (from == address(0) || to == address(0)) {
            super._update(from, to, value);
            _correctDividends(from, to, value);
            return;
        }

        // Pausable
        if (isPausable) _requireNotPaused();

        // โหมดปันผล: เหรียญที่ส่งเข้าสัญญาตรง ๆ จะไม่มีเจ้าของและไม่ถูกแจก — ปฏิเสธไว้ก่อน
        // (ค่าธรรมเนียมเข้ากองใช้ super._update ตรง ไม่ผ่านจุดนี้ · การเคลมผ่านจุดนี้แต่ to = ผู้เคลม)
        if (rewardType >= 1) require(to != address(this), "RT: send to pool");

        // Blacklist
        if (isBlacklistEnabled) {
            require(!blacklisted[from], "RT: sender blacklisted");
            require(!blacklisted[to], "RT: recipient blacklisted");
        }

        // Vesting check: ตรวจว่า sender มี locked tokens หรือไม่
        if (vestingDuration > 0 && vestingSchedules[from].totalAmount > 0) {
            uint256 locked = _lockedAmount(from);
            require(
                super.balanceOf(from) - locked >= value,
                "RT: exceeds unlocked balance"
            );
        }

        // Calculate reward fee
        uint256 feeAmount = 0;
        if (rewardRateBps > 0 && !isExcludedFromFee[from] && !isExcludedFromFee[to]) {
            feeAmount = (value * rewardRateBps) / 10000;
        }

        // ส่งยอดหลักก่อน แล้วค่อยแจกค่าธรรมเนียม — เหรียญที่ผู้ส่งกำลังส่งออกไป
        // จึงไม่ได้ส่วนแบ่งจากค่าธรรมเนียมของการโอนครั้งนี้เอง
        super._update(from, to, value - feeAmount);
        _correctDividends(from, to, value - feeAmount);

        if (feeAmount > 0) {
            if (rewardType == 0) {
                // Reflection = เผาค่าธรรมเนียมทิ้ง ซัพพลายลด
                // สัดส่วนของผู้ถือทุกคนจึงเพิ่มขึ้นตามส่วนโดยไม่ต้องมีบัญชีคู่ขนาน
                _tFeeTotal += feeAmount;
                super._update(from, address(0), feeAmount);
            } else {
                // Dividend/Staking: ค่าธรรมเนียมเข้ากองในสัญญา แล้วแจกให้ผู้ถือที่ถืออยู่ตอนนี้
                super._update(from, address(this), feeAmount);
                _correctDividends(from, address(this), feeAmount);
                _distributeDividends(feeAmount);
            }
            emit RewardDistributed(feeAmount);
        }
    }

    // ═══════════════════════════════════════════
    //  REFLECTION
    // ═══════════════════════════════════════════

    /// @notice Total reflection fees collected
    function totalReflectionFees() external view returns (uint256) {
        return _tFeeTotal;
    }

    // ═══════════════════════════════════════════
    //  DIVIDEND
    // ═══════════════════════════════════════════

    //
    // 🐞 บั๊กเดิม (แก้ 2026-11-30): _updateDividendTracking ว่างเปล่า และไม่เคยเขียน
    // dividendCorrection เลย ส่วนแบ่งจึงคิดจาก "ยอดที่ถืออยู่ตอนนี้ × dividendPerShare ทั้งประวัติ"
    // คนที่ซื้อทีหลังเคลมปันผลย้อนหลังได้ทั้งก้อน และย้ายเหรียญไปกระเป๋าใหม่แล้วเคลมซ้ำได้เรื่อย ๆ
    // (เชน gas ฟรี ทำซ้ำได้ไม่จำกัด) จนกองปันผลหมด
    //
    // แก้ด้วยวิธีมาตรฐาน (magnified dividend + correction): ทุกครั้งที่ยอดของกระเป๋าเปลี่ยน
    // บันทึกค่าชดเชย = dividendPerShare × ยอดที่เปลี่ยน กระเป๋าจึงได้ปันผลเฉพาะช่วงที่ถือจริง
    // ตัวสัญญาเอง (กองปันผล) ไม่นับเป็นผู้ถือ และไม่อยู่ในตัวหาร
    //
    // ⚠ แก้ในซอร์สเท่านั้น — RewardTokenCreator ที่ deploy แล้ว (0x08D4…4938, ผูกกับ factory 0x4daE…518C
    // แบบ immutable) ยังสร้างโค้ดรุ่นเก่า ต้อง deploy creator + factory ใหม่ก่อน: docs/REWARD-TOKEN-ONCHAIN.md

    /// @dev ซัพพลายที่มีสิทธิ์รับปันผล = ทั้งหมด ลบเหรียญที่อยู่ในกองของสัญญาเอง
    function _eligibleSupply() internal view returns (uint256) {
        return totalSupply() - super.balanceOf(address(this));
    }

    function _distributeDividends(uint256 amount) internal {
        uint256 pending = undistributedDividends + amount;
        uint256 eligible = _eligibleSupply();
        // ไม่มีผู้มีสิทธิ์ หรือเหลือน้อยผิดปกติ — พักไว้ ทบไปแจกรอบหน้า (ไม่ค้างในสัญญาถาวร)
        if (eligible == 0 || eligible * MIN_ELIGIBLE_DIVISOR < totalSupply()) {
            undistributedDividends = pending;
            return;
        }
        undistributedDividends = 0;
        dividendPerShare += (pending * MAGNITUDE) / eligible;
        totalDividends += pending;
    }

    /// @dev เรียกหลังยอดเปลี่ยนทุกครั้ง (โอน, mint, burn, ค่าธรรมเนียมเข้ากอง, เคลม)
    function _correctDividends(address from, address to, uint256 value) private {
        if (rewardType == 0 || value == 0 || dividendPerShare == 0) return;
        int256 magnified = SafeCast.toInt256(dividendPerShare * value);
        if (from != address(0) && from != address(this)) {
            dividendCorrection[from] += magnified;
        }
        if (to != address(0) && to != address(this)) {
            dividendCorrection[to] -= magnified;
        }
    }

    /// @notice ปันผลสะสมทั้งหมดของกระเป๋า (รวมที่เคลมไปแล้ว)
    function accumulativeDividendOf(address account) public view returns (uint256) {
        if (account == address(this)) return 0;
        int256 magnified = SafeCast.toInt256(dividendPerShare * super.balanceOf(account))
            + dividendCorrection[account];
        // ตามคณิตศาสตร์ไม่ติดลบ — กันไว้เผื่อปัดเศษ
        return magnified > 0 ? uint256(magnified) / MAGNITUDE : 0;
    }

    /// @notice Claim accumulated dividends
    function claimDividend() external {
        require(rewardType >= 1, "RT: not dividend mode");
        uint256 claimable = _withdrawableDividendOf(msg.sender);
        require(claimable > 0, "RT: no dividends");

        // Check minimum hold
        if (minHoldForReward > 0) {
            require(balanceOf(msg.sender) >= minHoldForReward, "RT: below min hold");
        }

        withdrawnDividends[msg.sender] += claimable;
        _transfer(address(this), msg.sender, claimable);
        emit DividendClaimed(msg.sender, claimable);
    }

    function _withdrawableDividendOf(address account) internal view returns (uint256) {
        // คนที่ขายหมดแล้วยังมีสิทธิ์เคลมปันผลของช่วงที่เคยถือ จึงไม่ตัดทิ้งเมื่อยอดเป็นศูนย์
        uint256 total = accumulativeDividendOf(account);
        uint256 withdrawn = withdrawnDividends[account];
        return total > withdrawn ? total - withdrawn : 0;
    }

    /// @notice View claimable dividends
    function withdrawableDividendOf(address account) external view returns (uint256) {
        return _withdrawableDividendOf(account);
    }

    // ═══════════════════════════════════════════
    //  VESTING
    // ═══════════════════════════════════════════

    /// @notice Create vesting schedule for an address
    function createVesting(address beneficiary, uint256 amount) external onlyOwner {
        require(vestingDuration > 0, "RT: vesting disabled");
        require(vestingSchedules[beneficiary].totalAmount == 0, "RT: vesting exists");
        require(amount > 0, "RT: zero amount");

        // Transfer tokens to beneficiary (locked)
        _transfer(msg.sender, beneficiary, amount);

        vestingSchedules[beneficiary] = VestingSchedule({
            totalAmount: amount,
            released: 0,
            startTime: block.timestamp
        });

        emit VestingCreated(beneficiary, amount, block.timestamp);
    }

    /// @notice Release vested tokens
    function releaseVested() external {
        VestingSchedule storage schedule = vestingSchedules[msg.sender];
        require(schedule.totalAmount > 0, "RT: no vesting");

        uint256 releasable = _releasableAmount(msg.sender);
        require(releasable > 0, "RT: nothing to release");

        schedule.released += releasable;
        emit VestingReleased(msg.sender, releasable);
    }

    function _releasableAmount(address account) internal view returns (uint256) {
        VestingSchedule memory schedule = vestingSchedules[account];
        if (schedule.totalAmount == 0) return 0;

        uint256 elapsed = block.timestamp - schedule.startTime;

        // ยังไม่ผ่าน cliff
        if (elapsed < vestingCliff) return 0;

        // ผ่าน vesting duration ทั้งหมด
        if (elapsed >= vestingDuration) {
            return schedule.totalAmount - schedule.released;
        }

        // Linear release หลัง cliff
        uint256 vested = (schedule.totalAmount * elapsed) / vestingDuration;
        return vested > schedule.released ? vested - schedule.released : 0;
    }

    function _lockedAmount(address account) internal view returns (uint256) {
        VestingSchedule memory schedule = vestingSchedules[account];
        if (schedule.totalAmount == 0) return 0;

        uint256 releasable = _releasableAmount(account);
        uint256 totalUnlocked = schedule.released + releasable;
        return schedule.totalAmount > totalUnlocked
            ? schedule.totalAmount - totalUnlocked
            : 0;
    }

    /// @notice View locked amount
    function lockedAmountOf(address account) external view returns (uint256) {
        return _lockedAmount(account);
    }

    /// @notice View releasable amount
    function releasableAmountOf(address account) external view returns (uint256) {
        return _releasableAmount(account);
    }

    // ═══════════════════════════════════════════
    //  MINT / BURN
    // ═══════════════════════════════════════════

    function mint(address to, uint256 amount) external onlyOwner {
        require(isMintable, "RT: minting disabled");
        require(rewardType == 0 || totalSupply() + amount <= MAX_SUPPLY, "RT: supply too large");
        _mint(to, amount);
    }

    function burn(uint256 amount) external {
        require(isBurnable, "RT: burning disabled");
        _burn(msg.sender, amount);
    }

    // ═══════════════════════════════════════════
    //  OWNER FUNCTIONS
    // ═══════════════════════════════════════════

    function pause() external onlyOwner {
        require(isPausable, "RT: not pausable");
        _pause();
    }

    function unpause() external onlyOwner {
        require(isPausable, "RT: not pausable");
        _unpause();
    }

    function setBlacklist(address account, bool status) external onlyOwner {
        require(isBlacklistEnabled, "RT: blacklist disabled");
        require(account != owner(), "RT: cannot blacklist owner");
        // blacklist ตัวสัญญา = ทุกการเคลมปันผล revert ผู้ถือทั้งหมดถูกแช่แข็งส่วนแบ่ง
        require(account != address(this), "RT: cannot blacklist pool");
        blacklisted[account] = status;
        emit Blacklisted(account, status);
    }

    function setExcludedFromFee(address account, bool excluded) external onlyOwner {
        isExcludedFromFee[account] = excluded;
    }
}
