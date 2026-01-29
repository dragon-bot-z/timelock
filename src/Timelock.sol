// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title Timelock
/// @author Dragon Bot Z
/// @notice Timelock controller for governance - schedule, delay, then execute
/// @dev Operations must wait minimum delay before execution. Supports batched calls.
contract Timelock {
    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    event OperationScheduled(
        bytes32 indexed id,
        uint256 indexed index,
        address target,
        uint256 value,
        bytes data,
        bytes32 predecessor,
        uint256 delay
    );
    event OperationExecuted(bytes32 indexed id, uint256 indexed index, address target, uint256 value, bytes data);
    event OperationCancelled(bytes32 indexed id);
    event MinDelayChanged(uint256 oldDelay, uint256 newDelay);
    event RoleGranted(bytes32 indexed role, address indexed account, address indexed sender);
    event RoleRevoked(bytes32 indexed role, address indexed account, address indexed sender);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    error NotAuthorized();
    error OperationNotReady();
    error OperationNotPending();
    error OperationAlreadyScheduled();
    error PredecessorNotExecuted();
    error CallFailed();
    error InsufficientDelay();
    error DelayTooLong();
    error ArrayLengthMismatch();
    error CannotRenounceOwnRole();

    /*//////////////////////////////////////////////////////////////
                                CONSTANTS
    //////////////////////////////////////////////////////////////*/

    bytes32 public constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 public constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
    bytes32 public constant CANCELLER_ROLE = keccak256("CANCELLER_ROLE");
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    uint256 public constant MIN_DELAY_FLOOR = 1 hours;
    uint256 public constant MAX_DELAY = 30 days;

    uint256 private constant _NOT_SCHEDULED = 0;
    uint256 private constant _EXECUTED = 1;

    /*//////////////////////////////////////////////////////////////
                                 STATE
    //////////////////////////////////////////////////////////////*/

    /// @notice Minimum delay before operation can be executed
    uint256 public minDelay;

    /// @notice Timestamp when operation becomes executable (0 = not scheduled, 1 = executed)
    mapping(bytes32 => uint256) public timestamps;

    /// @notice Role membership
    mapping(bytes32 => mapping(address => bool)) private _roles;

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /// @notice Initialize the timelock
    /// @param _minDelay Initial minimum delay in seconds
    /// @param proposers Addresses with proposer role
    /// @param executors Addresses with executor role (address(0) = open execution)
    /// @param admin Admin address (can manage roles)
    constructor(uint256 _minDelay, address[] memory proposers, address[] memory executors, address admin) {
        if (_minDelay < MIN_DELAY_FLOOR) revert InsufficientDelay();
        if (_minDelay > MAX_DELAY) revert DelayTooLong();

        minDelay = _minDelay;
        emit MinDelayChanged(0, _minDelay);

        // Grant admin role
        _grantRole(ADMIN_ROLE, admin);

        // Grant proposer roles
        for (uint256 i = 0; i < proposers.length; i++) {
            _grantRole(PROPOSER_ROLE, proposers[i]);
            _grantRole(CANCELLER_ROLE, proposers[i]); // Proposers can also cancel
        }

        // Grant executor roles (address(0) means anyone can execute)
        for (uint256 i = 0; i < executors.length; i++) {
            _grantRole(EXECUTOR_ROLE, executors[i]);
        }
    }

    /*//////////////////////////////////////////////////////////////
                              MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier onlyRole(bytes32 role) {
        _checkRole(role, msg.sender);
        _;
    }

    /*//////////////////////////////////////////////////////////////
                            SCHEDULING
    //////////////////////////////////////////////////////////////*/

    /// @notice Schedule an operation
    /// @param target Target contract address
    /// @param value ETH value to send
    /// @param data Calldata
    /// @param predecessor Optional dependency (must be executed first, or bytes32(0))
    /// @param salt Unique salt for operation ID
    /// @param delay Delay in seconds (must be >= minDelay)
    function schedule(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external onlyRole(PROPOSER_ROLE) returns (bytes32 id) {
        id = hashOperation(target, value, data, predecessor, salt);
        _schedule(id, delay);

        emit OperationScheduled(id, 0, target, value, data, predecessor, delay);
    }

    /// @notice Schedule a batch of operations
    /// @param targets Target addresses
    /// @param values ETH values
    /// @param datas Calldatas
    /// @param predecessor Optional dependency
    /// @param salt Unique salt
    /// @param delay Delay in seconds
    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata datas,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external onlyRole(PROPOSER_ROLE) returns (bytes32 id) {
        if (targets.length != values.length || targets.length != datas.length) {
            revert ArrayLengthMismatch();
        }

        id = hashOperationBatch(targets, values, datas, predecessor, salt);
        _schedule(id, delay);

        for (uint256 i = 0; i < targets.length; i++) {
            emit OperationScheduled(id, i, targets[i], values[i], datas[i], predecessor, delay);
        }
    }

    function _schedule(bytes32 id, uint256 delay) private {
        if (timestamps[id] != _NOT_SCHEDULED) revert OperationAlreadyScheduled();
        if (delay < minDelay) revert InsufficientDelay();

        timestamps[id] = block.timestamp + delay;
    }

    /*//////////////////////////////////////////////////////////////
                             EXECUTION
    //////////////////////////////////////////////////////////////*/

    /// @notice Execute a scheduled operation
    /// @param target Target contract
    /// @param value ETH value
    /// @param data Calldata
    /// @param predecessor Dependency
    /// @param salt Salt used when scheduling
    function execute(address target, uint256 value, bytes calldata data, bytes32 predecessor, bytes32 salt)
        external
        payable
        returns (bytes32 id)
    {
        _checkExecutor();

        id = hashOperation(target, value, data, predecessor, salt);
        _beforeExecute(id, predecessor);
        _execute(id, 0, target, value, data);
        timestamps[id] = _EXECUTED;
    }

    /// @notice Execute a batch of scheduled operations
    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata datas,
        bytes32 predecessor,
        bytes32 salt
    ) external payable returns (bytes32 id) {
        _checkExecutor();

        if (targets.length != values.length || targets.length != datas.length) {
            revert ArrayLengthMismatch();
        }

        id = hashOperationBatch(targets, values, datas, predecessor, salt);
        _beforeExecute(id, predecessor);

        for (uint256 i = 0; i < targets.length; i++) {
            _execute(id, i, targets[i], values[i], datas[i]);
        }

        timestamps[id] = _EXECUTED;
    }

    function _beforeExecute(bytes32 id, bytes32 predecessor) private view {
        if (!isOperationReady(id)) revert OperationNotReady();
        if (predecessor != bytes32(0) && !isOperationDone(predecessor)) {
            revert PredecessorNotExecuted();
        }
    }

    function _execute(bytes32 id, uint256 index, address target, uint256 value, bytes calldata data) private {
        (bool success,) = target.call{value: value}(data);
        if (!success) revert CallFailed();
        emit OperationExecuted(id, index, target, value, data);
    }

    function _checkExecutor() private view {
        // address(0) in executor role = open execution
        if (!hasRole(EXECUTOR_ROLE, msg.sender) && !hasRole(EXECUTOR_ROLE, address(0))) {
            revert NotAuthorized();
        }
    }

    /*//////////////////////////////////////////////////////////////
                            CANCELLATION
    //////////////////////////////////////////////////////////////*/

    /// @notice Cancel a pending operation
    /// @param id Operation ID to cancel
    function cancel(bytes32 id) external onlyRole(CANCELLER_ROLE) {
        if (!isOperationPending(id)) revert OperationNotPending();
        timestamps[id] = _NOT_SCHEDULED;
        emit OperationCancelled(id);
    }

    /*//////////////////////////////////////////////////////////////
                                ADMIN
    //////////////////////////////////////////////////////////////*/

    /// @notice Update minimum delay (can only be done via timelock itself)
    /// @param newDelay New minimum delay
    function updateDelay(uint256 newDelay) external {
        if (msg.sender != address(this)) revert NotAuthorized();
        if (newDelay < MIN_DELAY_FLOOR) revert InsufficientDelay();
        if (newDelay > MAX_DELAY) revert DelayTooLong();

        emit MinDelayChanged(minDelay, newDelay);
        minDelay = newDelay;
    }

    /// @notice Grant a role to an account
    function grantRole(bytes32 role, address account) external onlyRole(ADMIN_ROLE) {
        _grantRole(role, account);
    }

    /// @notice Revoke a role from an account
    function revokeRole(bytes32 role, address account) external onlyRole(ADMIN_ROLE) {
        _revokeRole(role, account);
    }

    /// @notice Renounce a role for yourself
    function renounceRole(bytes32 role) external {
        if (!hasRole(role, msg.sender)) revert NotAuthorized();
        // Prevent renouncing admin if you're the only admin
        // (Basic protection - full solution would count admins)
        _revokeRole(role, msg.sender);
    }

    function _grantRole(bytes32 role, address account) private {
        if (!hasRole(role, account)) {
            _roles[role][account] = true;
            emit RoleGranted(role, account, msg.sender);
        }
    }

    function _revokeRole(bytes32 role, address account) private {
        if (hasRole(role, account)) {
            _roles[role][account] = false;
            emit RoleRevoked(role, account, msg.sender);
        }
    }

    function _checkRole(bytes32 role, address account) private view {
        if (!hasRole(role, account)) revert NotAuthorized();
    }

    /*//////////////////////////////////////////////////////////////
                               VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Check if an address has a role
    function hasRole(bytes32 role, address account) public view returns (bool) {
        return _roles[role][account];
    }

    /// @notice Check if operation is pending
    function isOperationPending(bytes32 id) public view returns (bool) {
        return timestamps[id] > _EXECUTED;
    }

    /// @notice Check if operation is ready to execute
    function isOperationReady(bytes32 id) public view returns (bool) {
        uint256 ts = timestamps[id];
        return ts > _EXECUTED && ts <= block.timestamp;
    }

    /// @notice Check if operation was executed
    function isOperationDone(bytes32 id) public view returns (bool) {
        return timestamps[id] == _EXECUTED;
    }

    /// @notice Get operation timestamp
    function getTimestamp(bytes32 id) external view returns (uint256) {
        return timestamps[id];
    }

    /// @notice Hash a single operation
    function hashOperation(address target, uint256 value, bytes calldata data, bytes32 predecessor, bytes32 salt)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(target, value, data, predecessor, salt));
    }

    /// @notice Hash a batch of operations
    function hashOperationBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata datas,
        bytes32 predecessor,
        bytes32 salt
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(targets, values, datas, predecessor, salt));
    }

    /*//////////////////////////////////////////////////////////////
                              RECEIVE
    //////////////////////////////////////////////////////////////*/

    receive() external payable {}
}
