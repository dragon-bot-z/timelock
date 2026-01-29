// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console2} from "forge-std/Test.sol";
import {Timelock} from "../src/Timelock.sol";

/// @dev Mock target contract for testing
contract MockTarget {
    uint256 public value;
    bool public shouldRevert;

    function setValue(uint256 _value) external payable {
        if (shouldRevert) revert("MockRevert");
        value = _value;
    }

    function setRevert(bool _shouldRevert) external {
        shouldRevert = _shouldRevert;
    }

    receive() external payable {}
}

contract TimelockTest is Test {
    Timelock public timelock;
    MockTarget public target;

    address public admin = address(0xAD00);
    address public proposer = address(0x1111);
    address public executor = address(0x2222);
    address public user = address(0x3333);

    uint256 public constant MIN_DELAY = 1 hours;
    bytes32 public constant SALT = keccak256("test");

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

    function setUp() public {
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;

        address[] memory executors = new address[](1);
        executors[0] = executor;

        timelock = new Timelock(MIN_DELAY, proposers, executors, admin);
        target = new MockTarget();

        // Fund timelock for tests that need ETH
        vm.deal(address(timelock), 10 ether);
    }

    /*//////////////////////////////////////////////////////////////
                              CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    function test_constructor_setsMinDelay() public view {
        assertEq(timelock.minDelay(), MIN_DELAY);
    }

    function test_constructor_grantsRoles() public view {
        assertTrue(timelock.hasRole(timelock.ADMIN_ROLE(), admin));
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), proposer));
        assertTrue(timelock.hasRole(timelock.CANCELLER_ROLE(), proposer));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), executor));
    }

    function test_constructor_revertsIfDelayTooShort() public {
        address[] memory proposers = new address[](0);
        address[] memory executors = new address[](0);

        vm.expectRevert(Timelock.InsufficientDelay.selector);
        new Timelock(30 minutes, proposers, executors, admin);
    }

    function test_constructor_revertsIfDelayTooLong() public {
        address[] memory proposers = new address[](0);
        address[] memory executors = new address[](0);

        vm.expectRevert(Timelock.DelayTooLong.selector);
        new Timelock(31 days, proposers, executors, admin);
    }

    /*//////////////////////////////////////////////////////////////
                              SCHEDULING
    //////////////////////////////////////////////////////////////*/

    function test_schedule_success() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        bytes32 id = timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        assertTrue(timelock.isOperationPending(id));
        assertEq(timelock.getTimestamp(id), block.timestamp + MIN_DELAY);
    }

    function test_schedule_emitsEvent() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));
        bytes32 expectedId = timelock.hashOperation(address(target), 0, data, bytes32(0), SALT);

        vm.expectEmit(true, true, true, true);
        emit OperationScheduled(expectedId, 0, address(target), 0, data, bytes32(0), MIN_DELAY);

        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);
    }

    function test_schedule_revertsIfNotProposer() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(user);
        vm.expectRevert(Timelock.NotAuthorized.selector);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);
    }

    function test_schedule_revertsIfAlreadyScheduled() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.startPrank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.expectRevert(Timelock.OperationAlreadyScheduled.selector);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);
        vm.stopPrank();
    }

    function test_schedule_revertsIfDelayTooShort() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        vm.expectRevert(Timelock.InsufficientDelay.selector);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, 30 minutes);
    }

    /*//////////////////////////////////////////////////////////////
                            BATCH SCHEDULING
    //////////////////////////////////////////////////////////////*/

    function test_scheduleBatch_success() public {
        address[] memory targets = new address[](2);
        targets[0] = address(target);
        targets[1] = address(target);

        uint256[] memory values = new uint256[](2);
        values[0] = 0;
        values[1] = 1 ether;

        bytes[] memory datas = new bytes[](2);
        datas[0] = abi.encodeCall(MockTarget.setValue, (10));
        datas[1] = abi.encodeCall(MockTarget.setValue, (20));

        vm.prank(proposer);
        bytes32 id = timelock.scheduleBatch(targets, values, datas, bytes32(0), SALT, MIN_DELAY);

        assertTrue(timelock.isOperationPending(id));
    }

    function test_scheduleBatch_revertsOnLengthMismatch() public {
        address[] memory targets = new address[](2);
        uint256[] memory values = new uint256[](1); // Mismatch
        bytes[] memory datas = new bytes[](2);

        vm.prank(proposer);
        vm.expectRevert(Timelock.ArrayLengthMismatch.selector);
        timelock.scheduleBatch(targets, values, datas, bytes32(0), SALT, MIN_DELAY);
    }

    /*//////////////////////////////////////////////////////////////
                              EXECUTION
    //////////////////////////////////////////////////////////////*/

    function test_execute_success() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        bytes32 id = timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        // Wait for delay
        vm.warp(block.timestamp + MIN_DELAY);

        vm.prank(executor);
        timelock.execute(address(target), 0, data, bytes32(0), SALT);

        assertEq(target.value(), 42);
        assertTrue(timelock.isOperationDone(id));
    }

    function test_execute_withValue() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (100));
        uint256 sendValue = 1 ether;

        vm.prank(proposer);
        timelock.schedule(address(target), sendValue, data, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        uint256 targetBalanceBefore = address(target).balance;

        vm.prank(executor);
        timelock.execute(address(target), sendValue, data, bytes32(0), SALT);

        assertEq(address(target).balance, targetBalanceBefore + sendValue);
        assertEq(target.value(), 100);
    }

    function test_execute_emitsEvent() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));
        bytes32 id = timelock.hashOperation(address(target), 0, data, bytes32(0), SALT);

        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        vm.expectEmit(true, true, true, true);
        emit OperationExecuted(id, 0, address(target), 0, data);

        vm.prank(executor);
        timelock.execute(address(target), 0, data, bytes32(0), SALT);
    }

    function test_execute_revertsIfNotReady() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        // Don't wait
        vm.prank(executor);
        vm.expectRevert(Timelock.OperationNotReady.selector);
        timelock.execute(address(target), 0, data, bytes32(0), SALT);
    }

    function test_execute_revertsIfNotScheduled() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(executor);
        vm.expectRevert(Timelock.OperationNotReady.selector);
        timelock.execute(address(target), 0, data, bytes32(0), SALT);
    }

    function test_execute_revertsIfNotExecutor() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        vm.prank(user);
        vm.expectRevert(Timelock.NotAuthorized.selector);
        timelock.execute(address(target), 0, data, bytes32(0), SALT);
    }

    function test_execute_revertsIfCallFails() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        // Make target revert
        target.setRevert(true);

        vm.prank(executor);
        vm.expectRevert(Timelock.CallFailed.selector);
        timelock.execute(address(target), 0, data, bytes32(0), SALT);
    }

    /*//////////////////////////////////////////////////////////////
                          PREDECESSOR DEPENDENCY
    //////////////////////////////////////////////////////////////*/

    function test_execute_withPredecessor() public {
        bytes memory data1 = abi.encodeCall(MockTarget.setValue, (1));
        bytes memory data2 = abi.encodeCall(MockTarget.setValue, (2));
        bytes32 salt1 = keccak256("first");
        bytes32 salt2 = keccak256("second");

        vm.startPrank(proposer);
        bytes32 op1 = timelock.schedule(address(target), 0, data1, bytes32(0), salt1, MIN_DELAY);
        timelock.schedule(address(target), 0, data2, op1, salt2, MIN_DELAY);
        vm.stopPrank();

        vm.warp(block.timestamp + MIN_DELAY);

        // Try to execute op2 before op1
        vm.prank(executor);
        vm.expectRevert(Timelock.PredecessorNotExecuted.selector);
        timelock.execute(address(target), 0, data2, op1, salt2);

        // Execute op1 first
        vm.prank(executor);
        timelock.execute(address(target), 0, data1, bytes32(0), salt1);

        // Now op2 works
        vm.prank(executor);
        timelock.execute(address(target), 0, data2, op1, salt2);

        assertEq(target.value(), 2);
    }

    /*//////////////////////////////////////////////////////////////
                            BATCH EXECUTION
    //////////////////////////////////////////////////////////////*/

    function test_executeBatch_success() public {
        address[] memory targets = new address[](2);
        targets[0] = address(target);
        targets[1] = address(target);

        uint256[] memory values = new uint256[](2);
        values[0] = 0;
        values[1] = 0;

        bytes[] memory datas = new bytes[](2);
        datas[0] = abi.encodeCall(MockTarget.setValue, (10));
        datas[1] = abi.encodeCall(MockTarget.setValue, (20));

        vm.prank(proposer);
        bytes32 id = timelock.scheduleBatch(targets, values, datas, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        vm.prank(executor);
        timelock.executeBatch(targets, values, datas, bytes32(0), SALT);

        // Last call sets value to 20
        assertEq(target.value(), 20);
        assertTrue(timelock.isOperationDone(id));
    }

    /*//////////////////////////////////////////////////////////////
                             CANCELLATION
    //////////////////////////////////////////////////////////////*/

    function test_cancel_success() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        bytes32 id = timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        assertTrue(timelock.isOperationPending(id));

        vm.prank(proposer); // Proposers also have canceller role
        timelock.cancel(id);

        assertFalse(timelock.isOperationPending(id));
        assertEq(timelock.getTimestamp(id), 0);
    }

    function test_cancel_emitsEvent() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));
        bytes32 id = timelock.hashOperation(address(target), 0, data, bytes32(0), SALT);

        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.expectEmit(true, false, false, false);
        emit OperationCancelled(id);

        vm.prank(proposer);
        timelock.cancel(id);
    }

    function test_cancel_revertsIfNotCanceller() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        bytes32 id = timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.prank(user);
        vm.expectRevert(Timelock.NotAuthorized.selector);
        timelock.cancel(id);
    }

    function test_cancel_revertsIfNotPending() public {
        bytes32 randomId = keccak256("not scheduled");

        vm.prank(proposer);
        vm.expectRevert(Timelock.OperationNotPending.selector);
        timelock.cancel(randomId);
    }

    /*//////////////////////////////////////////////////////////////
                          OPEN EXECUTION
    //////////////////////////////////////////////////////////////*/

    function test_openExecution() public {
        // Deploy with address(0) as executor = anyone can execute
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;

        address[] memory executors = new address[](1);
        executors[0] = address(0);

        Timelock openTimelock = new Timelock(MIN_DELAY, proposers, executors, admin);

        MockTarget openTarget = new MockTarget();
        bytes memory data = abi.encodeCall(MockTarget.setValue, (99));

        vm.prank(proposer);
        openTimelock.schedule(address(openTarget), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        // Random user can execute
        vm.prank(user);
        openTimelock.execute(address(openTarget), 0, data, bytes32(0), SALT);

        assertEq(openTarget.value(), 99);
    }

    /*//////////////////////////////////////////////////////////////
                            UPDATE DELAY
    //////////////////////////////////////////////////////////////*/

    function test_updateDelay_viaSelf() public {
        uint256 newDelay = 2 hours;
        bytes memory data = abi.encodeCall(Timelock.updateDelay, (newDelay));

        vm.prank(proposer);
        timelock.schedule(address(timelock), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        vm.prank(executor);
        timelock.execute(address(timelock), 0, data, bytes32(0), SALT);

        assertEq(timelock.minDelay(), newDelay);
    }

    function test_updateDelay_revertsIfNotSelf() public {
        vm.prank(admin);
        vm.expectRevert(Timelock.NotAuthorized.selector);
        timelock.updateDelay(2 hours);
    }

    function test_updateDelay_revertsIfTooShort() public {
        bytes memory data = abi.encodeCall(Timelock.updateDelay, (30 minutes));

        vm.prank(proposer);
        timelock.schedule(address(timelock), 0, data, bytes32(0), SALT, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY);

        vm.prank(executor);
        vm.expectRevert(Timelock.CallFailed.selector);
        timelock.execute(address(timelock), 0, data, bytes32(0), SALT);
    }

    /*//////////////////////////////////////////////////////////////
                            ROLE MANAGEMENT
    //////////////////////////////////////////////////////////////*/

    function test_grantRole() public {
        address newProposer = address(0x123);
        bytes32 proposerRole = timelock.PROPOSER_ROLE();

        vm.prank(admin);
        timelock.grantRole(proposerRole, newProposer);

        assertTrue(timelock.hasRole(proposerRole, newProposer));
    }

    function test_grantRole_revertsIfNotAdmin() public {
        bytes32 proposerRole = timelock.PROPOSER_ROLE();

        vm.prank(user);
        vm.expectRevert(Timelock.NotAuthorized.selector);
        timelock.grantRole(proposerRole, user);
    }

    function test_revokeRole() public {
        bytes32 proposerRole = timelock.PROPOSER_ROLE();

        vm.prank(admin);
        timelock.revokeRole(proposerRole, proposer);

        assertFalse(timelock.hasRole(proposerRole, proposer));
    }

    function test_renounceRole() public {
        bytes32 proposerRole = timelock.PROPOSER_ROLE();

        vm.prank(proposer);
        timelock.renounceRole(proposerRole);

        assertFalse(timelock.hasRole(proposerRole, proposer));
    }

    function test_renounceRole_revertsIfNoRole() public {
        bytes32 proposerRole = timelock.PROPOSER_ROLE();

        vm.prank(user);
        vm.expectRevert(Timelock.NotAuthorized.selector);
        timelock.renounceRole(proposerRole);
    }

    /*//////////////////////////////////////////////////////////////
                               VIEWS
    //////////////////////////////////////////////////////////////*/

    function test_isOperationPending() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        // Not scheduled yet
        bytes32 id = timelock.hashOperation(address(target), 0, data, bytes32(0), SALT);
        assertFalse(timelock.isOperationPending(id));

        // Schedule
        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);
        assertTrue(timelock.isOperationPending(id));

        // Execute
        vm.warp(block.timestamp + MIN_DELAY);
        vm.prank(executor);
        timelock.execute(address(target), 0, data, bytes32(0), SALT);
        assertFalse(timelock.isOperationPending(id));
    }

    function test_isOperationReady() public {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));
        bytes32 id = timelock.hashOperation(address(target), 0, data, bytes32(0), SALT);

        // Not scheduled
        assertFalse(timelock.isOperationReady(id));

        // Schedule
        vm.prank(proposer);
        timelock.schedule(address(target), 0, data, bytes32(0), SALT, MIN_DELAY);
        assertFalse(timelock.isOperationReady(id)); // Not ready yet

        // After delay
        vm.warp(block.timestamp + MIN_DELAY);
        assertTrue(timelock.isOperationReady(id));
    }

    function test_hashOperation_deterministic() public view {
        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        bytes32 hash1 = timelock.hashOperation(address(target), 1 ether, data, bytes32(0), SALT);
        bytes32 hash2 = timelock.hashOperation(address(target), 1 ether, data, bytes32(0), SALT);

        assertEq(hash1, hash2);
    }

    function test_receive_acceptsETH() public {
        uint256 balanceBefore = address(timelock).balance;

        (bool success,) = address(timelock).call{value: 1 ether}("");
        assertTrue(success);

        assertEq(address(timelock).balance, balanceBefore + 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                             FUZZ TESTS
    //////////////////////////////////////////////////////////////*/

    function testFuzz_schedule_delayRange(uint256 delay) public {
        delay = bound(delay, MIN_DELAY, 30 days);

        bytes memory data = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(proposer);
        bytes32 id = timelock.schedule(address(target), 0, data, bytes32(0), SALT, delay);

        assertEq(timelock.getTimestamp(id), block.timestamp + delay);
    }

    function testFuzz_hashOperation_unique(address _target, uint256 value, bytes calldata data, bytes32 salt)
        public
        view
    {
        // Bound value to prevent overflow when adding 1
        value = bound(value, 0, type(uint256).max - 1);
        
        bytes32 hash1 = timelock.hashOperation(_target, value, data, bytes32(0), salt);
        bytes32 hash2 = timelock.hashOperation(_target, value + 1, data, bytes32(0), salt);

        assertTrue(hash1 != hash2);
    }
}
