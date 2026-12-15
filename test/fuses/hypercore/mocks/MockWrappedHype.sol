// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title MockWrappedHype
/// @notice Test mock of WHYPE on HyperEVM that reproduces the behaviour of the canonical WETH9 contract.
/// @dev Behaviour copied from WETH9: 18 decimals, an empty-calldata transfer of native value mints WHYPE
///      (`receive`), `deposit` mints 1:1, `withdraw` burns and sends native value back with `transfer`, i.e. with
///      the fixed 2300 gas stipend and a revert when the recipient rejects the value. Allowances use the WETH9
///      convention: `type(uint256).max` is not decreased by `transferFrom`.
contract MockWrappedHype {
    string public name = "Wrapped HYPE";
    string public symbol = "WHYPE";
    uint8 public decimals = 18;

    event Approval(address src, address guy, uint256 wad);
    event Transfer(address src, address dst, uint256 wad);
    event Deposit(address dst, uint256 wad);
    event Withdrawal(address src, uint256 wad);

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    receive() external payable {
        deposit();
    }

    function deposit() public payable {
        balanceOf[msg.sender] += msg.value;
        emit Deposit(msg.sender, msg.value);
    }

    function withdraw(uint256 wad_) public {
        require(balanceOf[msg.sender] >= wad_);
        balanceOf[msg.sender] -= wad_;
        // `transfer` forwards exactly 2300 gas to the recipient, like WETH9
        payable(msg.sender).transfer(wad_);
        emit Withdrawal(msg.sender, wad_);
    }

    function totalSupply() public view returns (uint256) {
        return address(this).balance;
    }

    function approve(address guy_, uint256 wad_) public returns (bool) {
        allowance[msg.sender][guy_] = wad_;
        emit Approval(msg.sender, guy_, wad_);
        return true;
    }

    function transfer(address dst_, uint256 wad_) public returns (bool) {
        return transferFrom(msg.sender, dst_, wad_);
    }

    function transferFrom(address src_, address dst_, uint256 wad_) public returns (bool) {
        require(balanceOf[src_] >= wad_);

        if (src_ != msg.sender && allowance[src_][msg.sender] != type(uint256).max) {
            require(allowance[src_][msg.sender] >= wad_);
            allowance[src_][msg.sender] -= wad_;
        }

        balanceOf[src_] -= wad_;
        balanceOf[dst_] += wad_;

        emit Transfer(src_, dst_, wad_);

        return true;
    }
}
