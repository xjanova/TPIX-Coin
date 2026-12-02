// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title PublicToken — ERC-20 ที่ผู้ใช้สร้างเองผ่าน TPIXPublicTokenFactory
 * @notice ตัวเหรียญเรียบง่ายโดยตั้งใจ: supply เริ่มต้นเข้ากระเป๋าผู้สร้างทั้งหมด,
 *         ออฟชั่นมีแค่ mintable / burnable ที่ "ล็อกตอนสร้าง" (immutable) เปลี่ยนทีหลังไม่ได้
 *         ผู้สร้างเป็น owner ของเหรียญ — factory ไม่เก็บสิทธิ์ใด ๆ ไว้ที่ตัวเหรียญ
 */
contract PublicToken is ERC20, Ownable {
    uint8 private immutable _tokenDecimals;
    bool public immutable mintable;
    bool public immutable burnable;

    error NotMintable();
    error NotBurnable();

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        uint256 initialSupply_,
        address owner_,
        bool mintable_,
        bool burnable_
    ) ERC20(name_, symbol_) Ownable(owner_) {
        _tokenDecimals = decimals_;
        mintable = mintable_;
        burnable = burnable_;
        if (initialSupply_ > 0) _mint(owner_, initialSupply_);
    }

    function decimals() public view override returns (uint8) {
        return _tokenDecimals;
    }

    function mint(address to, uint256 amount) external onlyOwner {
        if (!mintable) revert NotMintable();
        _mint(to, amount);
    }

    function burn(uint256 amount) external {
        if (!burnable) revert NotBurnable();
        _burn(msg.sender, amount);
    }

    function burnFrom(address account, uint256 amount) external {
        if (!burnable) revert NotBurnable();
        _spendAllowance(account, msg.sender, amount);
        _burn(account, amount);
    }
}

/**
 * @title TPIXPublicTokenFactory — ให้ผู้ใช้สร้างเหรียญ ERC-20 เองบน TPIX Chain (4289)
 * @notice ต่างจาก TPIXTokenFactoryV2 (create* เป็น onlyOwner — เว็บใช้กระเป๋าเซิร์ฟเวอร์เรียกแทนผู้ใช้):
 *         ตัวนี้ "ใครก็เรียก createToken ได้เอง" โดยจ่ายค่าธรรมเนียมเป็น TPIX native
 *         - ค่าธรรมเนียมตั้งได้ (เพดาน MAX_FEE) ต้องส่ง msg.value ให้ตรงเป๊ะ → ไม่มีเงินค้างในสัญญา
 *           และโอนต่อให้ feeRecipient ทันทีในธุรกรรมเดียวกัน
 *         - pause/unpause โดย owner (ตอน pause สร้างเหรียญใหม่ไม่ได้ ส่วนเหรียญที่สร้างแล้วไม่ถูกกระทบ)
 *         - owner ใช้ Ownable2Step (ต้อง accept) และ renounce ไม่ได้ — ส่งต่อให้ TPIXOwnerTimelock ได้ตามแบบ repo
 *         - กันซ้ำ: symbol ไม่ซ้ำกันทั้ง factory (ไม่สนตัวพิมพ์เล็ก/ใหญ่) + owner จอง symbol สงวนได้
 *         - ตรวจพารามิเตอร์: ชื่อ/symbol ความยาวและตัวอักษร, decimals ไม่เกิน 18, supply เริ่มต้นไม่เป็น 0
 *
 * เป็นสัญญาใหม่ทั้งตัว ไม่แตะ bytecode ของสัญญาที่ deploy แล้ว (V2 + creators ยังเหมือนเดิม)
 * คอมไพล์ด้วย solc 0.8.24 / evmVersion london (hardhat.config.js pin ไฟล์ใต้ token-factory ให้อัตโนมัติ)
 */
contract TPIXPublicTokenFactory is Ownable2Step, Pausable, ReentrancyGuard {
    uint256 public constant MAX_FEE = 10_000 ether;
    uint256 public constant MAX_NAME_LENGTH = 64;
    uint256 public constant MAX_SYMBOL_LENGTH = 12;
    uint8 public constant MAX_DECIMALS = 18;
    uint256 public constant MAX_INITIAL_SUPPLY = type(uint128).max;

    uint256 public creationFee;
    address public feeRecipient;

    struct TokenRecord {
        string name;
        string symbol;
        address creator;
        uint8 decimals;
        bool mintable;
        bool burnable;
        uint256 createdAt;
    }

    address[] public deployedTokens;
    mapping(address => TokenRecord) public tokenRecords;
    mapping(address => address[]) private _tokensOf;
    /// keccak256(symbol ตัวพิมพ์ใหญ่) => ถูกใช้แล้ว หรือถูกสงวน
    mapping(bytes32 => bool) public symbolTaken;
    /// keccak256(symbol ตัวพิมพ์ใหญ่) => owner สงวนไว้ (ปลดได้ ต่างจาก symbol ที่มีเหรียญใช้อยู่)
    mapping(bytes32 => bool) public symbolReserved;

    event TokenCreated(
        address indexed token,
        address indexed creator,
        string name,
        string symbol,
        uint8 decimals,
        uint256 initialSupply,
        bool mintable,
        bool burnable,
        uint256 feePaid
    );
    event CreationFeeChanged(uint256 oldFee, uint256 newFee);
    event FeeRecipientChanged(address indexed oldRecipient, address indexed newRecipient);
    event SymbolReservationChanged(bytes32 indexed symbolHash, string symbol, bool reserved);

    error InvalidName();
    error InvalidSymbol();
    error InvalidDecimals();
    error InvalidSupply();
    error SymbolAlreadyUsed();
    error WrongFee(uint256 expected, uint256 sent);
    error FeeAboveMax();
    error ZeroAddress();
    error FeeTransferFailed();
    error SymbolNotReserved();
    error RenounceDisabled();

    constructor(address initialOwner, address feeRecipient_, uint256 creationFee_) Ownable(initialOwner) {
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        if (creationFee_ > MAX_FEE) revert FeeAboveMax();
        feeRecipient = feeRecipient_;
        creationFee = creationFee_;
        // symbol ของเหรียญหลักบนเชน กันคนสร้างเหรียญปลอมชื่อซ้ำ
        _reserve("TPIX");
        _reserve("WTPIX");
        _reserve("USDT");
    }

    // ═══════════════════════════════════════════
    //  CREATE (ทุกคนเรียกได้)
    // ═══════════════════════════════════════════

    /**
     * @notice สร้างเหรียญ ERC-20 ใหม่ ผู้เรียกเป็นเจ้าของเหรียญและได้รับ supply เริ่มต้นทั้งหมด
     * @param initialSupply หน่วยเล็กสุด (รวม decimals แล้ว) เช่น 1,000,000 เหรียญ ทศนิยม 18 = 1_000_000e18
     */
    function createToken(
        string calldata name_,
        string calldata symbol_,
        uint8 decimals_,
        uint256 initialSupply,
        bool mintable_,
        bool burnable_
    ) external payable whenNotPaused nonReentrant returns (address token) {
        if (msg.value != creationFee) revert WrongFee(creationFee, msg.value);
        if (!_validName(bytes(name_))) revert InvalidName();
        if (!_validSymbol(bytes(symbol_))) revert InvalidSymbol();
        if (decimals_ > MAX_DECIMALS) revert InvalidDecimals();
        if (initialSupply == 0 || initialSupply > MAX_INITIAL_SUPPLY) revert InvalidSupply();

        bytes32 key = _symbolKey(bytes(symbol_));
        if (symbolTaken[key]) revert SymbolAlreadyUsed();
        symbolTaken[key] = true;

        token = address(new PublicToken(name_, symbol_, decimals_, initialSupply, msg.sender, mintable_, burnable_));

        deployedTokens.push(token);
        _tokensOf[msg.sender].push(token);
        tokenRecords[token] = TokenRecord({
            name: name_,
            symbol: symbol_,
            creator: msg.sender,
            decimals: decimals_,
            mintable: mintable_,
            burnable: burnable_,
            createdAt: block.timestamp
        });

        if (msg.value > 0) {
            (bool ok, ) = feeRecipient.call{value: msg.value}("");
            if (!ok) revert FeeTransferFailed();
        }

        emit TokenCreated(token, msg.sender, name_, symbol_, decimals_, initialSupply, mintable_, burnable_, msg.value);
    }

    // ═══════════════════════════════════════════
    //  ADMIN (owner — ส่งต่อให้ timelock ได้)
    // ═══════════════════════════════════════════

    function setCreationFee(uint256 newFee) external onlyOwner {
        if (newFee > MAX_FEE) revert FeeAboveMax();
        emit CreationFeeChanged(creationFee, newFee);
        creationFee = newFee;
    }

    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        emit FeeRecipientChanged(feeRecipient, newRecipient);
        feeRecipient = newRecipient;
    }

    function reserveSymbol(string calldata symbol_) external onlyOwner {
        if (!_validSymbol(bytes(symbol_))) revert InvalidSymbol();
        if (symbolTaken[_symbolKey(bytes(symbol_))]) revert SymbolAlreadyUsed();
        _reserve(symbol_);
    }

    /// ปลดเฉพาะ symbol ที่ owner สงวนไว้ — symbol ที่มีเหรียญใช้อยู่แล้วปลดไม่ได้ (กันซ้ำของจริง)
    function releaseSymbol(string calldata symbol_) external onlyOwner {
        bytes32 key = _symbolKey(bytes(symbol_));
        if (!symbolReserved[key]) revert SymbolNotReserved();
        symbolReserved[key] = false;
        symbolTaken[key] = false;
        emit SymbolReservationChanged(key, symbol_, false);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// ปิด renounce — owner หายไปแล้วจะแก้ค่าธรรมเนียม/pause ไม่ได้อีก
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ═══════════════════════════════════════════
    //  VIEW
    // ═══════════════════════════════════════════

    function totalTokens() external view returns (uint256) {
        return deployedTokens.length;
    }

    function tokensOf(address creator) external view returns (address[] memory) {
        return _tokensOf[creator];
    }

    function tokensOfCount(address creator) external view returns (uint256) {
        return _tokensOf[creator].length;
    }

    /// แบ่งหน้า — คืนช่วง [offset, offset+limit) ของ deployedTokens
    function getTokens(uint256 offset, uint256 limit) external view returns (address[] memory page) {
        uint256 total = deployedTokens.length;
        if (offset >= total) return new address[](0);
        uint256 end = offset + limit;
        if (end > total) end = total;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) page[i - offset] = deployedTokens[i];
    }

    function isSymbolAvailable(string calldata symbol_) external view returns (bool) {
        return _validSymbol(bytes(symbol_)) && !symbolTaken[_symbolKey(bytes(symbol_))];
    }

    // ═══════════════════════════════════════════
    //  INTERNAL
    // ═══════════════════════════════════════════

    function _reserve(string memory symbol_) internal {
        bytes32 key = _symbolKey(bytes(symbol_));
        symbolTaken[key] = true;
        symbolReserved[key] = true;
        emit SymbolReservationChanged(key, symbol_, true);
    }

    /// ตัวอักษร A-Z a-z 0-9 . _ - เท่านั้น ยาว 1..MAX_SYMBOL_LENGTH ไบต์ (กันช่องว่าง/ยูนิโค้ดหลอกตา)
    function _validSymbol(bytes memory s) internal pure returns (bool) {
        if (s.length == 0 || s.length > MAX_SYMBOL_LENGTH) return false;
        for (uint256 i = 0; i < s.length; i++) {
            bytes1 c = s[i];
            bool ok = (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) ||
                c == 0x2E || c == 0x5F || c == 0x2D;
            if (!ok) return false;
        }
        return true;
    }

    /// ชื่อ: ยาว 1..MAX_NAME_LENGTH ไบต์, ไม่ขึ้น/ลงท้ายด้วยช่องว่าง, ไม่มี control char (< 0x20, 0x7F)
    function _validName(bytes memory n) internal pure returns (bool) {
        if (n.length == 0 || n.length > MAX_NAME_LENGTH) return false;
        if (n[0] == 0x20 || n[n.length - 1] == 0x20) return false;
        for (uint256 i = 0; i < n.length; i++) {
            if (n[i] < 0x20 || n[i] == 0x7F) return false;
        }
        return true;
    }

    function _symbolKey(bytes memory s) internal pure returns (bytes32) {
        bytes memory up = new bytes(s.length);
        for (uint256 i = 0; i < s.length; i++) {
            bytes1 c = s[i];
            up[i] = (c >= 0x61 && c <= 0x7A) ? bytes1(uint8(c) - 32) : c;
        }
        return keccak256(up);
    }
}
