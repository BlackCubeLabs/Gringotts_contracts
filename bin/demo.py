#!/usr/bin/env python3
"""Deploy and exercise the local-only market against a disposable, unforked Anvil."""
import argparse
import http.client
import json
from pathlib import Path
import socket
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
USD, TAO = 10**6, 10**18
ALL = 2**256 - 1
HOST = "127.0.0.1"


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def encode(cmd, signature, *args):
    return subprocess.check_output(
        ["cast", cmd, signature, *map(str, args)], text=True, cwd=ROOT
    ).strip()


class Market:
    def __init__(self, process, port):
        self.process, self.port = process, port
        for _ in range(120):
            try:
                version = self.rpc("web3_clientVersion")
                break
            except OSError:
                time.sleep(0.05)
        else:
            raise TimeoutError("Anvil did not start")
        check(version.lower().startswith("anvil/"), "Expected Anvil")
        check(int(self.rpc("eth_chainId"), 16) == 31337, "Expected local chain ID")
        fork = self.rpc("anvil_nodeInfo")["forkConfig"]
        check(fork["forkUrl"] is None and fork["forkBlockNumber"] is None, "Refusing fork")
        self.accounts = self.rpc("eth_accounts")

    def rpc(self, method, *args):
        check(self.process.poll() is None, "Our Anvil exited")
        conn = http.client.HTTPConnection(HOST, self.port, timeout=5)
        try:
            body = json.dumps(dict(id=1, jsonrpc="2.0", method=method, params=args))
            conn.request("POST", "/", body, {"Content-Type": "application/json"})
            result = json.load(conn.getresponse())
            if "error" in result:
                raise RuntimeError(f"{method} failed: {result['error']}")
            return result["result"]
        finally:
            conn.close()

    def send(self, sender, data, to=None, value=0):
        tx = {"from": sender, "data": data, "gas": hex(7_500_000), "value": hex(value)}
        if to:
            tx["to"] = to
        h = self.rpc("eth_sendTransaction", tx)
        for _ in range(100):
            receipt = self.rpc("eth_getTransactionReceipt", h)
            if receipt:
                check(int(receipt["status"], 16) == 1, f"Transaction reverted: {h}")
                return receipt
            time.sleep(0.05)
        raise TimeoutError(h)

    def deploy(self, name, signature=None, *args):
        artifact = ROOT / "out" / f"{name}.sol" / f"{name}.json"
        data = json.loads(artifact.read_text())["bytecode"]["object"]
        if signature:
            data += encode("abi-encode", signature, *args)[2:]
        return self.send(self.accounts[0], data)["contractAddress"]

    def write(self, sender, contract, fn, *args, value=0):
        self.send(sender, encode("calldata", fn, *args), contract, value)

    def read(self, fn, *args):
        call = {"to": self.pool, "data": encode("calldata", fn, *args)}
        return int(self.rpc("eth_call", call, "latest"), 16)

    def price(self, dollars):
        for who in self.accounts[1:4]:
            self.write(who, self.oracle, "report(uint256,uint256)", dollars * USD, USD)

    def setup(self):
        admin, *reporters = self.accounts[:4]
        self.usdc = self.deploy("MockUSDC")
        self.oracle = self.deploy("PriceOracle", "args(address[3])", "[" + ",".join(reporters) + "]")
        self.pool = self.deploy("LendingPool", "args(address,address,address)", self.usdc, self.oracle, admin)
        self.price(150)
        for who in self.accounts[4:8]:
            self.write(admin, self.usdc, "mint(address,uint256)", who, 200_000 * USD)
            self.write(who, self.usdc, "approve(address,uint256)", self.pool, ALL)
        lender, borrower = self.accounts[4:6]
        self.write(lender, self.pool, "supply(uint256,address)", 100_000 * USD, lender)
        self.write(borrower, self.pool, "depositCollateral(uint256)", 1_000 * TAO, value=1_000 * TAO)
        self.write(borrower, self.pool, "borrow(uint256)", 60_000 * USD)
        hf = self.read("getHealthFactor(address)", borrower)
        check(2_124_900_000_000_000_000 <= hf <= 2_125_100_000_000_000_000, "Health factor mismatch")
        print("PASS  100,000 mUSDC supplied, 1,000 TAO deposited, 60,000 mUSDC borrowed")

    def close(self):
        lender, borrower, liquidator = self.accounts[4:7]
        self.price(60)
        check(self.read("getHealthFactor(address)", borrower) < TAO, "Missing crash signal")
        self.write(liquidator, self.pool, "liquidate(address,uint256)", borrower, 10_000 * USD)
        check(self.read("collateralOf(address)", borrower) == 820 * TAO, "Wrong liquidation amount")
        print("PASS  $60 stress price, 10,000 mUSDC liquidated for 180 TAO")
        self.write(borrower, self.pool, "repay(uint256)", ALL)
        self.write(borrower, self.pool, "withdrawCollateral(uint256)", 820 * TAO)
        assets = self.read("supplyOf(address)", lender)
        self.write(lender, self.pool, "withdraw(uint256,address)", assets, lender)
        for metric in ("totalCollateral", "totalDebtAssets", "totalSupplyAssets", "totalSupplyShares", "totalDebtShares"):
            check(self.read(metric + "()") == 0, f"{metric} was not zero")
        print("PASS  Loan repaid, all collateral returned or seized, lender exited")

    def serve(self):
        manifest = ROOT / "local-deployment.json"
        info = {
            "rpc": f"http://{HOST}:{self.port}", "chainId": 31337, "pool": self.pool,
            "usdc": self.usdc, "oracle": self.oracle, "guardian": self.accounts[0],
            "reporters": self.accounts[1:4], "lender": self.accounts[4],
            "borrower": self.accounts[5], "liquidator": self.accounts[6], "user": self.accounts[7],
        }
        manifest.write_text(json.dumps(info, indent=2) + "\n")
        print(f"Serving locally until Ctrl+C. Session addresses in {manifest}", flush=True)
        try:
            self.process.wait()
        finally:
            manifest.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serve", action="store_true", help="keep the seeded position open until Ctrl+C")
    parser.add_argument("--port", type=int, default=0, help="unused local TCP port, or 0 for automatic")
    args = parser.parse_args()
    subprocess.run(["forge", "build", "--skip", "test", "--quiet"], cwd=ROOT, check=True)
    with socket.socket() as sock:
        sock.bind((HOST, args.port))
        port = sock.getsockname()[1]
    command = ["anvil", "--silent", "--host", HOST, "--port", str(port), "--chain-id", "31337"]
    node = subprocess.Popen(command, cwd=ROOT, stdout=subprocess.DEVNULL)
    try:
        market = Market(node, port)
        market.setup()
        if args.serve:
            market.serve()
        else:
            market.close()
    except KeyboardInterrupt:
        pass
    finally:
        node.terminate()
        node.wait(timeout=10)


if __name__ == "__main__":
    main()
