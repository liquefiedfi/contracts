// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface ILAEROMinter {
    function LIQUID_TOKEN() external view returns (address);
}

/// @title Liquefied AERO (LAERO)
/// @notice Minted 1:1 for the weight deposited into Aero's USDC Autopilot through the LiquefiedAutopilot.
/// @dev - Only the minter mints, and only a holder or an approved spender burns.
///      - The owner (the Safe) sets the minter and rescues stray tokens.
contract LiquefiedAERO is ERC20, ERC20Burnable, Ownable2Step {
    using SafeERC20 for IERC20;

    address public minter;

    event MinterSet(address indexed previousMinter, address indexed newMinter);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);

    error NotMinter();
    error WrongMinter();
    error ZeroAddress();
    error RenounceDisabled();

    /// @param _owner The Safe.
    constructor(address _owner) ERC20("Liquefied AERO", "LAERO") Ownable(_owner) {}

    function mint(address to, uint256 amount) external {
        // zero minter means nobody, not the zero address
        if (msg.sender != minter || minter == address(0)) revert NotMinter();
        _mint(to, amount);
    }

    /// @notice Set the minter: a contract whose `LIQUID_TOKEN()` is this token (the LiquefiedAutopilot), or zero to
    ///         stop minting.
    function setMinter(address newMinter) external onlyOwner {
        if (newMinter != address(0)) {
            if (newMinter.code.length == 0 || ILAEROMinter(newMinter).LIQUID_TOKEN() != address(this)) {
                revert WrongMinter();
            }
        }
        emit MinterSet(minter, newMinter);
        minter = newMinter;
    }

    /// @notice Send a token held here to `to`, LAERO included: nothing here is owed to anyone.
    function rescueERC20(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        token.safeTransfer(to, amount);
        emit TokensRescued(address(token), to, amount);
    }

    /// @notice Disabled: the minter must stay replaceable.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }
}
