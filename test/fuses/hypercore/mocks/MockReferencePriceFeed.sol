// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title MockReferencePriceFeed
/// @notice Test-only Chainlink-style reference feed for the HyperCore reference price gate. The answer, the
///         `updatedAt` stamp and the decimals are settable, and the feed can be put into three failure modes:
///         `latestRoundData()` reverts, `latestRoundData()` returns fewer than 160 bytes, or `decimals()` reverts.
/// @dev Defaults after construction: 8 decimals, answer 6_871_500_000 (equal to the 18-decimal mark of the base
///      fixture, 68.715 USD), `updatedAt` = construction time, no failure mode.
contract MockReferencePriceFeed {
    /// @dev Thrown by `latestRoundData()` in revert mode.
    error MockReferencePriceFeedRevert();
    /// @dev Thrown by `decimals()` when `decimals()` revert mode is on.
    error MockReferencePriceFeedDecimalsRevert();

    uint8 private _decimals;
    int256 private _answer;
    uint256 private _updatedAt;
    bool private _revertLatestRoundData;
    bool private _shortReturn;
    bool private _revertDecimals;

    constructor(uint8 decimals_, int256 answer_) {
        _decimals = decimals_;
        _answer = answer_;
        _updatedAt = block.timestamp;
    }

    /// @notice Sets the signed answer returned by `latestRoundData()` (zero and negative values are allowed).
    function setAnswer(int256 answer_) external {
        _answer = answer_;
    }

    /// @notice Sets the `updatedAt` stamp returned by `latestRoundData()` (any value, including the future and 0).
    function setUpdatedAt(uint256 updatedAt_) external {
        _updatedAt = updatedAt_;
    }

    /// @notice Sets the decimals returned by `decimals()`.
    function setDecimals(uint8 decimals_) external {
        _decimals = decimals_;
    }

    /// @notice Sets answer and `updatedAt` in one call.
    function setRound(int256 answer_, uint256 updatedAt_) external {
        _answer = answer_;
        _updatedAt = updatedAt_;
    }

    /// @notice When true, `latestRoundData()` reverts with `MockReferencePriceFeedRevert`.
    function setRevertLatestRoundData(bool enabled_) external {
        _revertLatestRoundData = enabled_;
    }

    /// @notice When true, `latestRoundData()` succeeds but returns only 128 bytes (four words).
    function setShortReturn(bool enabled_) external {
        _shortReturn = enabled_;
    }

    /// @notice When true, `decimals()` reverts with `MockReferencePriceFeedDecimalsRevert`.
    function setRevertDecimals(bool enabled_) external {
        _revertDecimals = enabled_;
    }

    function decimals() external view returns (uint8) {
        if (_revertDecimals) {
            revert MockReferencePriceFeedDecimalsRevert();
        }
        return _decimals;
    }

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        if (_revertLatestRoundData) {
            revert MockReferencePriceFeedRevert();
        }
        if (_shortReturn) {
            int256 shortAnswer = _answer;
            uint256 shortUpdatedAt = _updatedAt;
            // solhint-disable-next-line no-inline-assembly
            assembly {
                mstore(0x00, 1)
                mstore(0x20, shortAnswer)
                mstore(0x40, shortUpdatedAt)
                mstore(0x60, shortUpdatedAt)
                return(0x00, 0x80)
            }
        }
        return (1, _answer, _updatedAt, _updatedAt, 1);
    }
}
