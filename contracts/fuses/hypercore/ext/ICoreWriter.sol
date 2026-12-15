// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

interface ICoreWriter {
    function sendRawAction(bytes calldata data) external;
}
