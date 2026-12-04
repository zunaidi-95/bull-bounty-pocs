// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

/// @title BullAgreement
/// @notice Programmable escrow: "pay B when X happens". The payer locks ETH or an ERC-20 together with a list of
///         conditions. When ALL conditions are true, anyone can release the funds to the payee. If they are not all true
///         by the expiry, anyone can refund the payer. Conditions are data, not code:
///           TimeAfter  - true once block.timestamp >= value
///           Attest     - true once `target` (an agent, an arbiter, a contract) has called attest()
///           CallGte    - staticcall(target, data) returns a uint256 >= value  (balances, prices, any onchain read)
///           CallLte    - staticcall(target, data) returns a uint256 <= value
///           CallGteHeld / CallLteHeld - same, but must stay true for HOLD seconds as seen by poke() (use for prices and balances)
///           DealSettled - the BullEscrow swap `value` at `target` has settled (chain deals together)
///           Unless     - true from time `value` on, unless `target` has objected before (objection window)
///           Quorum     - at least `value` of the addresses in `data` (abi.encode(address[])) have voted
///         The fee is paid in ETH at creation and goes to the treasury (the BullBurner: it buys BULL and burns it).
///         v3 (after the bug bounty): the signed fee quote now binds the payee, expiry, terms and the whole condition list (so a
///         calldata swap is impossible); quorum voters must be distinct; the payer cannot be the payee; every quote works once;
///         a payee that rejects ETH is credited and can claim() instead of locking the agreement; objections end with their window.
///         v5: release() and refund() can never revert because of a payout. Anything that cannot be sent (an ETH receiver that rejects it, a
///         paused or blocklisted ERC-20, a token that does not really move the amount) is credited to
///         owed[asset][account] and pulled with claim(asset) / claimTo(asset, to). Held call conditions record the last time they were seen false.
///         No owner, no admin, no upgrade path, no pause. Nobody can move the funds except by the rules above.
contract BullAgreement {
    enum Kind { TimeAfter, Attest, CallGte, CallLte, DealSettled, Unless, Quorum, CallGteHeld, CallLteHeld, Veto }
    enum Status { None, Open, Released, Refunded }

    struct Condition {
        Kind kind;
        address target;
        bytes data;
        uint256 value;
    }

    struct Params {
        address payee;
        address asset;     // address(0) = ETH
        uint256 amount;
        uint64 expiry;     // conditions must be met by then, afterwards the payer can be refunded
        bytes32 termsHash; // keccak256 of the human-readable terms, so the text and the contract can be matched
        Condition[] conditions;
    }

    struct Quote {
        uint256 feeWei;
        uint64 expiry;
        bytes sig;
    }

    struct Agreement {
        address payer;
        address payee;
        address asset;
        uint256 amount;
        uint64 expiry;
        Status status;
        bytes32 termsHash;
    }

    /// @dev Fee cap in native units. Arc's native coin is USDC with 18 decimals (1 unit = $1), so the cap there is 500 USDC-units instead of 0.5 ETH.
    uint256 public immutable MAX_FEE;
    uint256 public constant MAX_CONDITIONS = 8;
    uint256 public constant CALL_GAS = 100_000;
    /// @dev Held call conditions (prices, balances) must stay true for this long, observed by poke(). One-block manipulation cannot satisfy them.
    uint256 public constant HOLD = 600;
    /// @dev poke() must see the condition true at least this often. A longer silence restarts the hold, so two brief spikes with a gap
    ///      between them can no longer add up to a full hold. Release also needs a recent poke.
    uint256 public constant MAX_GAP = 300;

    address public immutable treasury;
    address public immutable feeSigner;

    uint256 public nextId = 1;
    mapping(uint256 => Agreement) private _a;
    mapping(uint256 => Condition[]) private _c;
    mapping(uint256 => mapping(uint256 => bool)) public attested;        // Attest: confirmed. Unless: objected.
    mapping(uint256 => mapping(uint256 => uint256)) public votes;         // Quorum: votes so far
    mapping(uint256 => mapping(uint256 => mapping(address => bool))) public voted;
    mapping(bytes32 => bool) public usedQuote;                            // a fee quote creates exactly one agreement
    mapping(address => mapping(address => uint256)) public owed;          // asset (0 = ETH) => account => amount that could not be sent (v5: per asset)
    mapping(uint256 => mapping(uint256 => uint64)) public attestedAt;     // Attest: when it was first confirmed (starts a Veto window)
    mapping(uint256 => mapping(uint256 => uint64)) public lastSeen;      // CallGteHeld/CallLteHeld: last time poke() saw it true
    mapping(uint256 => mapping(uint256 => uint64)) public since;          // CallGteHeld/CallLteHeld: when poke() first saw it true (0 = not currently true)
    mapping(uint256 => mapping(uint256 => uint64)) public lastFalse;      // CallGteHeld/CallLteHeld: last time poke() saw it false (v5, informational: since is reset then)

    event AgreementCreated(uint256 indexed id, address indexed payer, address indexed payee, address asset, uint256 amount, uint64 expiry, bytes32 termsHash);
    event Attested(uint256 indexed id, uint256 index, address indexed by);
    event Objected(uint256 indexed id, uint256 index, address indexed by);
    event Voted(uint256 indexed id, uint256 index, address indexed by, uint256 votes);
    event Released(uint256 indexed id, address indexed payee, uint256 amount);
    event Refunded(uint256 indexed id, address indexed payer, uint256 amount);
    event Owed(address indexed asset, address indexed to, uint256 amount);
    event Claimed(address indexed asset, address indexed to, uint256 amount);

    error BadInput();
    error BadQuote();
    error BadState();
    error NotMet();
    error NotAttester();
    error TransferFailed();
    error WrongAmount();
    error Reentrant();

    uint256 private _lock = 1;
    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    /// @notice The only escrow a DealSettled condition may point at. A mock escrow that always says "settled" can no longer release funds.
    address public immutable escrow;

    constructor(address _treasury, address _feeSigner, address _escrow) {
        if (_treasury == address(0) || _feeSigner == address(0) || _escrow == address(0)) revert BadInput();
        treasury = _treasury;
        feeSigner = _feeSigner;
        escrow = _escrow;
        MAX_FEE = block.chainid == 5042 ? 500 ether : 0.5 ether;
    }

    function agreement(uint256 id) external view returns (Agreement memory) {
        return _a[id];
    }

    function conditionsOf(uint256 id) external view returns (Condition[] memory) {
        return _c[id];
    }

    /// @notice For each condition: true if it is met right now.
    function metOf(uint256 id) public view returns (bool[] memory met) {
        Condition[] storage cs = _c[id];
        met = new bool[](cs.length);
        for (uint256 i = 0; i < cs.length; i++) met[i] = _met(id, i, cs[i]);
    }

    /// @notice Creates the agreement and locks the funds. ETH: send amount + fee. ERC-20: approve first, send only the fee.
    function createAgreement(Params memory p, Quote calldata q) external payable nonReentrant returns (uint256 id) {
        if (p.payee == address(0) || p.payee == msg.sender || p.payee == address(this) || p.amount == 0 || p.expiry <= block.timestamp) revert BadInput();
        if (p.conditions.length == 0 || p.conditions.length > MAX_CONDITIONS) revert BadInput();
        if (q.feeWei > MAX_FEE || q.expiry < block.timestamp) revert BadQuote();
        bytes32 qh = _quoteHash(p, q);
        if (_recover(keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", qh)), q.sig) != feeSigner || usedQuote[qh]) revert BadQuote();
        usedQuote[qh] = true;

        if (p.asset == address(0)) {
            if (msg.value != p.amount + q.feeWei) revert WrongAmount();
        } else {
            if (msg.value != q.feeWei) revert WrongAmount();
            _pull(p.asset, msg.sender, p.amount);
        }

        id = nextId++;
        _a[id] = Agreement({ payer: msg.sender, payee: p.payee, asset: p.asset, amount: p.amount, expiry: p.expiry, status: Status.Open, termsHash: p.termsHash });
        for (uint256 i = 0; i < p.conditions.length; i++) {
            Condition memory c = p.conditions[i];
            if (c.kind == Kind.Attest || c.kind == Kind.Unless) {
                if (c.target == address(0)) revert BadInput();
            } else if (c.kind == Kind.CallGte || c.kind == Kind.CallLte || c.kind == Kind.CallGteHeld || c.kind == Kind.CallLteHeld) {
                if (c.target == address(0) || c.data.length < 4) revert BadInput();
            } else if (c.kind == Kind.Veto) {
                // target = who may object, value = window in seconds, data = abi.encode(index of an earlier Attest condition). The window starts when that attestation happens.
                if (c.target == address(0) || c.value < 1 hours || c.value > 365 days || c.data.length != 32) revert BadInput();
                uint256 ai = abi.decode(c.data, (uint256));
                if (ai >= i || p.conditions[ai].kind != Kind.Attest) revert BadInput();
            } else if (c.kind == Kind.DealSettled) {
                if (c.target != escrow) revert BadInput();
            } else if (c.kind == Kind.Quorum) {
                _checkQuorum(c.data, c.value);
            }
            Condition storage s = _c[id].push();
            s.kind = c.kind;
            s.target = c.target;
            s.data = c.data;
            s.value = c.value;
        }
        emit AgreementCreated(id, msg.sender, p.payee, p.asset, p.amount, p.expiry, p.termsHash);

        if (q.feeWei > 0) {
            (bool ok, ) = treasury.call{value: q.feeWei}("");
            if (!ok) revert TransferFailed();
        }
    }

    /// @dev A quorum needs 1 to 10 distinct, non-zero voters and 1 <= k <= number of voters.
    function _checkQuorum(bytes memory data, uint256 k) private pure {
        address[] memory who = abi.decode(data, (address[]));
        if (who.length == 0 || who.length > 10 || k == 0 || k > who.length) revert BadInput();
        for (uint256 a = 0; a < who.length; a++) {
            if (who[a] == address(0)) revert BadInput();
            for (uint256 b = a + 1; b < who.length; b++) if (who[a] == who[b]) revert BadInput();
        }
    }

    /// @notice The party named in an Attest condition confirms it. Only that address can call this.
    function attest(uint256 id, uint256 index) external {
        Agreement storage a = _a[id];
        if (a.status != Status.Open || block.timestamp > a.expiry) revert BadState();
        Condition storage c = _c[id][index];
        if (c.kind != Kind.Attest) revert BadInput();
        if (msg.sender != c.target) revert NotAttester();
        attested[id][index] = true;
        if (attestedAt[id][index] == 0) attestedAt[id][index] = uint64(block.timestamp);
        emit Attested(id, index, msg.sender);
    }

    /// @notice The party named in an Unless condition objects. The condition then never becomes true, so the payee is not paid.
    ///         The objection right ends when the window ends (v3: it used to last until the expiry).
    function object(uint256 id, uint256 index) external {
        Agreement storage a = _a[id];
        if (a.status != Status.Open || block.timestamp > a.expiry) revert BadState();
        Condition storage c = _c[id][index];
        if (c.kind == Kind.Veto) {
            bytes memory d = c.data;
            uint64 at = attestedAt[id][abi.decode(d, (uint256))];
            if (at == 0 || block.timestamp >= uint256(at) + c.value) revert BadState(); // only inside the window that follows the confirmation
        } else {
            if (c.kind != Kind.Unless) revert BadInput();
            if (block.timestamp >= c.value) revert BadState();
        }
        if (msg.sender != c.target) revert NotAttester();
        attested[id][index] = true;
        emit Objected(id, index, msg.sender);
    }

    /// @notice One of the addresses of a Quorum condition votes yes (once).
    function vote(uint256 id, uint256 index) external {
        Agreement storage a = _a[id];
        if (a.status != Status.Open || block.timestamp > a.expiry) revert BadState();
        Condition storage c = _c[id][index];
        if (c.kind != Kind.Quorum) revert BadInput();
        address[] memory who = abi.decode(c.data, (address[]));
        bool listed;
        for (uint256 i = 0; i < who.length; i++) if (who[i] == msg.sender) { listed = true; break; }
        if (!listed) revert NotAttester();
        if (voted[id][index][msg.sender]) revert BadState();
        voted[id][index][msg.sender] = true;
        votes[id][index] += 1;
        emit Voted(id, index, msg.sender, votes[id][index]);
    }

    /// @notice Anyone can call this for a held call condition. It records when the condition was first seen true and clears
    ///         the record when it is seen false. The keeper calls it every few minutes.
    function poke(uint256 id, uint256 index) external {
        Agreement storage a = _a[id];
        if (a.status != Status.Open || block.timestamp > a.expiry) revert BadState();
        Condition storage c = _c[id][index];
        if (c.kind != Kind.CallGteHeld && c.kind != Kind.CallLteHeld) revert BadInput();
        // A caller must not be able to starve the read of gas and so reset a running hold. With this guard the staticcall below
        // always gets its full CALL_GAS (63/64 rule plus a margin), so a failed read is a real failure, not a gas trick.
        if (gasleft() < (CALL_GAS * 64) / 63 + 20_000) revert BadInput();
        if (_callMet(c)) {
            uint64 ls = lastSeen[id][index];
            if (since[id][index] == 0 || block.timestamp > uint256(ls) + MAX_GAP) since[id][index] = uint64(block.timestamp);
            lastSeen[id][index] = uint64(block.timestamp);
        } else {
            // v5: a false reading ends the run completely and is recorded.
            since[id][index] = 0;
            lastSeen[id][index] = 0;
            lastFalse[id][index] = uint64(block.timestamp);
        }
    }

    /// @notice Pays the payee once every condition is true. Anyone can call it.
    function release(uint256 id) external nonReentrant {
        Agreement storage a = _a[id];
        if (a.status != Status.Open || block.timestamp > a.expiry) revert BadState();
        Condition[] storage cs = _c[id];
        for (uint256 i = 0; i < cs.length; i++) if (!_met(id, i, cs[i])) revert NotMet();
        a.status = Status.Released;
        _send(a.asset, a.payee, a.amount);
        emit Released(id, a.payee, a.amount);
    }

    /// @notice After the expiry, anyone can send the funds back to the payer.
    function refund(uint256 id) external nonReentrant {
        Agreement storage a = _a[id];
        if (a.status != Status.Open || block.timestamp <= a.expiry) revert BadState();
        a.status = Status.Refunded;
        _send(a.asset, a.payer, a.amount);
        emit Refunded(id, a.payer, a.amount);
    }

    function _met(uint256 id, uint256 i, Condition storage c) private view returns (bool) {
        if (c.kind == Kind.TimeAfter) return block.timestamp >= c.value;
        if (c.kind == Kind.Attest) return attested[id][i];
        if (c.kind == Kind.Unless) return block.timestamp >= c.value && !attested[id][i];
        if (c.kind == Kind.Quorum) return votes[id][i] >= c.value;
        if (c.kind == Kind.Veto) {
            bytes memory d = c.data;
            uint64 at = attestedAt[id][abi.decode(d, (uint256))];
            return at != 0 && block.timestamp >= uint256(at) + c.value && !attested[id][i];
        }
        if (c.kind == Kind.DealSettled) {
            // BullEscrow.deals(id) returns 13 static words, the 10th is the status (2 = Settled).
            (bool ok2, bytes memory r2) = c.target.staticcall{gas: CALL_GAS}(abi.encodeWithSignature("deals(uint256)", c.value));
            if (!ok2 || r2.length < 13 * 32) return false;
            uint256 st;
            assembly { st := mload(add(r2, add(32, mul(9, 32)))) }
            return st == 2;
        }
        if (c.kind == Kind.CallGteHeld || c.kind == Kind.CallLteHeld) {
            // Satisfiable window: the run started at `since` (>= HOLD ago) and the latest poke that saw it true is at most MAX_GAP old.
            // (Both bounds are measured from different stamps: HOLD from `since`, freshness from `lastSeen`.)
            uint64 t = since[id][i];
            uint64 ls = lastSeen[id][i];
            return t != 0 && ls >= t && block.timestamp >= uint256(t) + HOLD && block.timestamp <= uint256(ls) + MAX_GAP && _callMet(c);
        }
        return _callMet(c);
    }

    function _callMet(Condition storage c) private view returns (bool) {
        (bool ok, bytes memory ret) = c.target.staticcall{gas: CALL_GAS}(c.data);
        if (!ok || ret.length < 32) return false;
        uint256 v = abi.decode(ret, (uint256)); // cannot revert: length >= 32 checked above
        return (c.kind == Kind.CallGte || c.kind == Kind.CallGteHeld) ? v >= c.value : v <= c.value;
    }

    /// @dev The quote binds the creator, the payee, the asset and amount, the expiry, the terms hash and EVERY condition, plus the fee and
    ///      the quote expiry. Hash = keccak256(abi.encode(chainid, this, creator, payee, asset, amount, expiry, termsHash, keccak256(abi.encode(conditions)), feeWei, quoteExpiry)),
    ///      signed EIP-191 over the raw hash. Built in two parts to stay clear of "stack too deep".
    function _quoteHash(Params memory p, Quote calldata q) private view returns (bytes32) {
        bytes memory b = abi.encode(block.chainid, address(this), msg.sender, p.payee, p.asset, p.amount);
        b = bytes.concat(b, abi.encode(p.expiry, p.termsHash, keccak256(abi.encode(p.conditions)), q.feeWei, q.expiry));
        return keccak256(b);
    }

    function _recover(bytes32 digest, bytes memory sig) private pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        if (v < 27) v += 27;
        return ecrecover(digest, v, r, s);
    }

    /// @dev Pull exactly `amount`. Fee-on-transfer / tax tokens are rejected on purpose. A malformed return value is a clean TransferFailed.
    function _pull(address token, address from, uint256 amount) private {
        (bool b0, uint256 bal0) = _bal(token);
        if (!b0) revert TransferFailed();
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(IERC20.transferFrom.selector, from, address(this), amount));
        if (!_retOk(ok, ret)) revert TransferFailed();
        (bool b1, uint256 bal1) = _bal(token);
        if (!b1 || bal1 < bal0 || bal1 - bal0 != amount) revert WrongAmount();
    }

    /// @notice Pulls an amount that could not be sent earlier (a receiver that rejected it, a paused or blocklisted token). `asset` = address(0) for ETH.
    function claim(address asset) external nonReentrant {
        _claim(asset, msg.sender);
    }

    /// @notice Like `claim`, but sends the credit to another wallet. For an account that can never receive the asset itself.
    function claimTo(address asset, address to) external nonReentrant {
        if (to == address(0)) revert BadInput();
        _claim(asset, to);
    }

    function _claim(address asset, address to) private {
        uint256 amount = owed[asset][msg.sender];
        if (amount == 0) revert BadState();
        owed[asset][msg.sender] = 0;
        if (!_trySend(asset, to, amount)) revert TransferFailed(); // the revert restores the credit
        emit Claimed(asset, to, amount);
    }

    /// @dev v5: never reverts because of the receiver or the token. What cannot be sent is credited (see `owed`, `claim`), so release and
    ///      refund can never be locked by a rejecting contract, a paused/blocklisted token or a token with a malformed return value.
    function _send(address token, address to, uint256 amount) private {
        if (!_trySend(token, to, amount)) {
            owed[token][to] += amount;
            emit Owed(token, to, amount);
        }
    }

    /// @dev ETH: plain call. ERC-20: the call must succeed, a return value of 32 bytes or more must start with a 1 word (a shorter or malformed one is not decoded: the balance check decides), and this contract's balance must
    ///      drop by at least `amount` (a token that says "true" without moving the tokens counts as failed). Nothing here can revert.
    function _trySend(address token, address to, uint256 amount) private returns (bool) {
        if (token == address(0)) {
            return _ethSend(to, amount);
        }
        (bool b0, uint256 bal0) = _bal(token);
        if (!b0) return false;
        (bool ok2, bytes memory ret) = token.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!_retOk(ok2, ret)) return false;
        (bool b1, uint256 bal1) = _bal(token);
        return b1 && bal0 >= bal1 && bal0 - bal1 >= amount;
    }

    /// @dev Native send that copies no return data (out size 0), so a receiver that returns a huge blob cannot make the caller run out of gas after the call. Forwards all remaining gas like a plain call; a failure is reported as false.
    function _ethSend(address to, uint256 amount) private returns (bool ok) {
        assembly {
            ok := call(gas(), to, amount, 0, 0, 0, 0)
        }
    }

    /// @dev Return-data check that cannot revert (no abi.decode of a bool): under 32 bytes (empty, USDT style, or malformed) is not decoded, the balance check of the caller decides; otherwise the first word must be exactly 1.
    function _retOk(bool ok, bytes memory ret) private pure returns (bool) {
        if (!ok) return false;
        if (ret.length < 32) return true; // empty (USDT style) or malformed: the balance check of the caller decides
        return abi.decode(ret, (uint256)) == 1;
    }

    function _bal(address token) private view returns (bool, uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(IERC20.balanceOf.selector, address(this)));
        if (!ok || ret.length < 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }
}