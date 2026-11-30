// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev kind: 0 V2 path; 1 single-pool V3 path; 2 native BNB/canonical WBNB wrap.
struct Branch { address adapter; uint8 kind; uint16 weightBps; address[] path; bytes v3Path; }
struct Stage { address tokenIn; address tokenOut; uint256 minOut; Branch[] branches; }
struct SwapParams {
    address tokenIn; address tokenOut; uint256 amountIn; uint256 minOut;
    address recipient; uint256 deadline; address feeToken; uint256 configVersion;
}
interface IFstAdapter {
    function aggregator() external view returns(address);
    function router() external view returns(address);
    function weth() external view returns(address);
    function quoter() external view returns(address);
    function swapExactTokensForTokens(address,uint256,uint256,address[] calldata,address,uint256) external returns(uint256);
    function swapExactTokensForEth(address,uint256,uint256,address[] calldata,address,uint256) external returns(uint256);
    function swapExactEthForTokens(uint256,address[] calldata,address,uint256) external payable returns(uint256);
    function executeTokenToToken(address,bytes calldata,uint256,uint256,address,uint256) external returns(uint256);
    function executeBuy(bytes calldata,uint256,address,uint256) external payable returns(uint256);
    function executeSell(address,bytes calldata,uint256,uint256,address,uint256) external returns(uint256);
}
interface IFstFactoryProvider { function factory() external view returns(address); function deployer() external view returns(address); function WETH9() external view returns(address); }
interface IFstFactory {
    function getPair(address,address) external view returns(address);
    function getPool(address,address,uint24) external view returns(address);
}
interface IFstPair {
    function token0() external view returns(address);
    function token1() external view returns(address);
    function getReserves() external view returns(uint112,uint112,uint32);
    function totalSupply() external view returns(uint256);
    function swap(uint256,uint256,address,bytes calldata) external;
}
interface IFstWrapped { function deposit() external payable; function withdraw(uint256) external; }
interface IFstV2Quote { function getAmountsOut(uint256,address[] calldata) external view returns(uint256[] memory); }
interface IBncbBeacon { function implementation() external view returns(address); }
interface IFstExactV3Adapter { function supportsExactV3Transfers() external pure returns(bool); }

/// @title FstSwap
/// @notice Exact-input BSC aggregator. One fee on the actual main-route amount.
/// Standard swaps retain their settlement fee rules. The separate direct-pool
/// entry takes a fixed sold-token fee on a one-pool swap of two other assets.
contract FstSwap {
    using SafeERC20 for IERC20;
    string public constant VERSION="2.5.0";
    uint16 public constant DIRECT_FEE_BPS=30;
    FstLinearExecutor public immutable linearExecutor;
    uint256 private constant BPS=10000;
    address public constant FIST=0xC9882dEF23bc42D53895b8361D0b1EDC7570Bc6A;
    address public constant USDT=0x55d398326f99059fF775485246999027B3197955;
    address public constant WBNB=0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address public constant ETH=0x2170Ed0880ac9A755fd29B2688956BD959F933F8;
    address public constant USDC=0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address public constant BNCB=0x4902C5ebc598265Ed2212b559B042De8a5Eeec3f;
    address private constant FSTSWAP_V2_ROUTER=0x1B6C9c20693afDE803B27F8782156c0f892ABC2d;
    address private constant PANCAKE_V2_ROUTER=0x10ED43C718714eb63d5aA57B78B54704E256024E;
    address private constant PANCAKE_V3_FACTORY=0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address private constant PANCAKE_V3_ROUTER=0x1b81D678ffb9C0263b24A97847620C99d213eB14;
    // The exact BeaconProxy runtime binds this immutable beacon address.
    address private constant BNCB_BEACON=0x156D6dce9a4f6139a3406F1f021F1A4880De93a3;
    address private constant BNCB_IMPLEMENTATION=0xCFEd6c4679297ea4889F8183bC057B4A86C64e46;
    bytes32 private constant BNCB_PROXY_HASH=0xdf946913977a2ed76735b4b2e66f2272d1a76af911c4e520655888c9e32269f9;
    bytes32 private constant BNCB_BEACON_HASH=0x80fbad22136c0abdce6e0f3cc46cd0572318e01b92dbd5b4d5795ef6e8808711;
    bytes32 private constant BNCB_IMPLEMENTATION_HASH=0x060dc28d4dd8d9bb8a381d4009bccbac129ce743a10b3d8aa0ffef5034b50544;
    address public owner;
    address public pendingOwner;
    address public feeReceiver;
    uint16 public platformFeeBps;
    address public defaultFeeToken=USDT;
    uint256 public feeConfigVersion=1;
    struct AdapterInfo { bool enabled; uint8 kind; address factory; address wrapped; }
    mapping(address=>AdapterInfo) public adapterInfo;
    mapping(address=>uint256) private wrappedRegistrations;
    struct DirectHop { address pair; address tokenIn; address tokenOut; address dex; uint256 stage; bool stageEnd; bool zeroForOne; }
    uint256 private locked;

    error Unauthorized(); error InvalidPath(); error NoRoute(); error Expired();
    error BelowMinimum(); error FeeRouteRequired(); error FeeConfigurationChanged();
    error InputNotConsumed(); error TransferMismatch(); error Reentrancy(); error DirectRouteRequired();
    error BncbIdentityChanged();
    event SwapExecuted(address indexed user,address indexed tokenIn,address indexed tokenOut,uint256 amountIn,uint256 amountOut,uint256 fee);
    event PlatformFeePaid(address indexed payer,address indexed token,uint256 amount);
    event FeeCharged(address indexed payer,address indexed token,uint256 baseAmount,uint256 amount,uint256 stage);
    event DirectFeeCharged(address indexed payer,address indexed token,uint256 baseAmount,uint256 nominalFee,uint256 receivedFee);
    event StageExecuted(uint256 indexed stage,address indexed tokenIn,address indexed tokenOut,uint256 amountIn,uint256 amountOut);
    event AdapterSet(address indexed adapter,uint8 kind,bool enabled,uint256 configVersion);
    event FeeSet(address indexed receiver,uint16 bps,uint256 configVersion);
    event DefaultFeeTokenSet(address indexed token,uint256 configVersion);
    event OwnershipTransferStarted(address indexed owner,address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner,address indexed newOwner);
    event Swept(address indexed token,address indexed to,uint256 amount);

    constructor(address receiver,uint16 bps,address owner_) {
        if(receiver==address(0)||receiver==address(this)||owner_==address(0)||bps>100) revert InvalidPath();
        feeReceiver=receiver; platformFeeBps=bps; owner=owner_;
        linearExecutor=new FstLinearExecutor();
    }
    modifier onlyOwner() { if(msg.sender!=owner) revert Unauthorized(); _; }
    modifier nonReentrant() { if(locked!=0) revert Reentrancy(); locked=1; _; locked=0; }
    function isFeeToken(address t) public pure returns(bool) { return t==address(0)||t==FIST||t==USDT||t==WBNB||t==ETH||t==USDC; }
    /// @notice Whether a token has code and may be tried as an exact-transfer V3 endpoint.
    /// @dev Pool availability, topology and the actual balance changes are checked separately.
    function isV3TradeToken(address token) external view returns(bool) {
        return token.code.length!=0&&(token!=BNCB||_bncbIdentityVerified());
    }
    function bncbIdentityVerified() external view returns(bool) { return _bncbIdentityVerified(); }
    function v3EndpointCodeHash(address token) external view returns(bytes32) {
        return token.code.length==0?bytes32(0):token.codehash;
    }
    function _bncbIdentityVerified() internal view virtual returns(bool) {
        return BNCB.codehash==BNCB_PROXY_HASH&&BNCB_BEACON.codehash==BNCB_BEACON_HASH
            &&BNCB_IMPLEMENTATION.codehash==BNCB_IMPLEMENTATION_HASH
            &&IBncbBeacon(BNCB_BEACON).implementation()==BNCB_IMPLEMENTATION;
    }
    /// @return mode 0 input; 1 final output; 2 intermediate main-route asset.
    function feePolicy(address input,address output) public view returns(uint8 mode,address token) {
        if(isFeeToken(input)) return(0,input);
        if(isFeeToken(output)) return(1,output);
        return(2,defaultFeeToken);
    }
    function adapters(address a) external view returns(bool) { return adapterInfo[a].enabled; }
    function setFee(address receiver,uint16 bps) external onlyOwner nonReentrant {
        if(receiver==address(0)||receiver==address(this)||bps>100) revert InvalidPath();
        feeReceiver=receiver; platformFeeBps=bps; emit FeeSet(receiver,bps,++feeConfigVersion);
    }
    function setDefaultFeeToken(address token) external onlyOwner nonReentrant {
        if(!isFeeToken(token)) revert InvalidPath(); defaultFeeToken=token;
        emit DefaultFeeTokenSet(token,++feeConfigVersion);
    }
    function setAdapter(address a,uint8 kind,bool enabled) external onlyOwner nonReentrant {
        AdapterInfo memory old=adapterInfo[a];
        if(old.enabled) wrappedRegistrations[old.wrapped]--;
        if(enabled) {
            if(a.code.length==0||kind>1||IFstAdapter(a).aggregator()!=address(this)) revert InvalidPath();
            address dex=IFstAdapter(a).router(); address wrapped=IFstAdapter(a).weth();
            if(dex.code.length==0||wrapped.code.length==0) revert InvalidPath();
            address factory=IFstFactoryProvider(kind==0?dex:IFstAdapter(a).quoter()).factory();
            if(factory.code.length==0) revert InvalidPath();
            if(kind==1) {
                IFstFactoryProvider quote=IFstFactoryProvider(IFstAdapter(a).quoter());
                IFstFactoryProvider execution=IFstFactoryProvider(dex);
                if(execution.factory()!=factory||execution.deployer()!=quote.deployer()||execution.WETH9()!=quote.WETH9()||execution.WETH9()!=wrapped) revert InvalidPath();
            }
            adapterInfo[a]=AdapterInfo(true,kind,factory,wrapped);
            wrappedRegistrations[wrapped]++;
        } else delete adapterInfo[a];
        emit AdapterSet(a,kind,enabled,++feeConfigVersion);
    }
    function transferOwnership(address next) external onlyOwner { if(next==address(0)||next==address(this)) revert InvalidPath(); pendingOwner=next; emit OwnershipTransferStarted(owner,next); }
    function acceptOwnership() external { if(msg.sender!=pendingOwner) revert Unauthorized(); emit OwnershipTransferred(owner,msg.sender); owner=msg.sender; pendingOwner=address(0); }
    function sweep(address token,address to) external onlyOwner nonReentrant {
        if(to==address(0)||to==address(this)) revert InvalidPath(); uint256 amount=_balance(token,address(this));
        if(amount!=0) _send(token,to,amount); emit Swept(token,to,amount);
    }

    function swapExactInput(SwapParams calldata p,Stage[] calldata stages) external payable nonReentrant returns(uint256 received) {
        if(block.timestamp>p.deadline) revert Expired();
        if(p.configVersion!=feeConfigVersion) revert FeeConfigurationChanged();
        if(p.amountIn==0||p.minOut==0||p.recipient==address(0)||p.recipient==address(this)||p.tokenIn==p.tokenOut) revert InvalidPath();
        (uint8 mode,address token)=feePolicy(p.tokenIn,p.tokenOut);
        if(p.feeToken!=token) revert FeeConfigurationChanged();
        bool direct=_linearV2(stages);
        (uint256 feeStage,DirectHop[] memory hops)=_validate(p,stages,mode,token,direct);
        if(direct) return _swapDirectV2(p,stages,mode,token,feeStage,hops);
        // Other assets can enter or leave custody only through an exact canonical V3 endpoint.
        _requireSettlementRoute(stages);
        return _swapHeld(p,stages,mode,token,feeStage);
    }
    /// @notice Execute a bounded canonical sequence without the split-route custody rules.
    function swapLinearExactInput(SwapParams calldata,Stage[] calldata) external payable nonReentrant returns(uint256) {
        return _delegateLinear();
    }
    /// @notice Hold exact V3 output before funding a selected V2 hop that taxes transfers into its pool.
    /// @dev Bit i selects custody after stage i. Unselected transitions still pay the destination directly.
    function swapLinearExactInputViaRouter(SwapParams calldata,Stage[] calldata,uint256) external payable nonReentrant returns(uint256) {
        return _delegateLinear();
    }
    function _delegateLinear() private returns(uint256) {
        (bool success,bytes memory result)=address(linearExecutor).delegatecall(msg.data);
        if(!success) assembly ("memory-safe") { revert(add(result,0x20),mload(result)) }
        return abi.decode(result,(uint256));
    }
    /// @notice Exchange two assets outside the settlement fee list in one canonical pool.
    /// @dev The caller selects this distinct fee mode explicitly. Other routes
    /// continue to use swapExactInput and its existing fee-policy validation.
    function swapDirectExactInput(SwapParams calldata p,Stage[] calldata stages) external nonReentrant returns(uint256 received) {
        if(block.timestamp>p.deadline) revert Expired();
        if(p.configVersion!=feeConfigVersion||p.feeToken!=p.tokenIn) revert FeeConfigurationChanged();
        if(p.amountIn==0||p.minOut==0||p.recipient==address(0)||p.recipient==address(this)||p.tokenIn==p.tokenOut
            ||isFeeToken(p.tokenIn)||isFeeToken(p.tokenOut)||p.tokenIn.code.length==0||p.tokenOut.code.length==0
            ||stages.length!=1||stages[0].branches.length!=1) revert InvalidPath();

        Stage calldata stage=stages[0];
        Branch calldata branch=stage.branches[0];
        DirectHop memory hop=_validateDirectPool(p,stage,branch);

        uint256 payerBefore=_balance(p.tokenIn,msg.sender);
        if(payerBefore<p.amountIn) revert TransferMismatch();
        uint256 nominalFee=Math.mulDiv(p.amountIn,DIRECT_FEE_BPS,BPS);
        uint256 fee=_takeDirectFee(p.tokenIn,p.amountIn,nominalFee);
        uint256 budget=p.amountIn-nominalFee;
        if(branch.kind==0) {
            received=_directHop(hop,_fundPair(hop,msg.sender,budget),p.recipient);
        } else {
            received=_swapDirectV3(p,branch,budget);
        }
        uint256 expected=payerBefore-p.amountIn;
        if(msg.sender==feeReceiver) expected+=nominalFee;
        if(_balance(p.tokenIn,msg.sender)!=expected) revert TransferMismatch();
        if(received<p.minOut||received<stage.minOut) revert BelowMinimum();
        emit StageExecuted(0,p.tokenIn,p.tokenOut,budget,received);
        emit SwapExecuted(msg.sender,p.tokenIn,p.tokenOut,p.amountIn,received,fee);
    }
    function _validateDirectPool(SwapParams calldata p,Stage calldata stage,Branch calldata branch) private view returns(DirectHop memory hop) {
        if(stage.tokenIn!=p.tokenIn||stage.tokenOut!=p.tokenOut||stage.minOut==0||branch.weightBps!=BPS) revert InvalidPath();
        AdapterInfo memory info=adapterInfo[branch.adapter];
        if(!info.enabled||info.kind!=branch.kind) revert NoRoute();
        if(branch.kind==0) {
            if(branch.path.length!=2||branch.v3Path.length!=0||branch.path[0]!=p.tokenIn||branch.path[1]!=p.tokenOut) revert InvalidPath();
            if(p.tokenIn==BNCB||p.tokenOut==BNCB) revert DirectRouteRequired();
            address dex=IFstAdapter(branch.adapter).router();
            if(dex!=FSTSWAP_V2_ROUTER&&dex!=PANCAKE_V2_ROUTER) revert DirectRouteRequired();
            address pair=IFstFactory(info.factory).getPair(p.tokenIn,p.tokenOut);
            if(pair.code.length==0) revert NoRoute();
            if(pair==feeReceiver) revert InvalidPath();
            address token0=IFstPair(pair).token0();address token1=IFstPair(pair).token1();
            bool forward=token0==p.tokenIn;
            if(forward?token1!=p.tokenOut:token0!=p.tokenOut||token1!=p.tokenIn) revert InvalidPath();
            return DirectHop(pair,p.tokenIn,p.tokenOut,dex,0,true,forward);
        }
        bytes calldata path=branch.v3Path;
        if(branch.kind!=1||branch.path.length!=0||path.length!=43||address(bytes20(path[:20]))!=p.tokenIn||address(bytes20(path[23:43]))!=p.tokenOut) revert InvalidPath();
        // Both endpoints already have code. Pass BNCB to the shared guard if
        // either endpoint requires its pinned identity.
        _requireExactV3Endpoint(stage,p.tokenOut==BNCB?p.tokenOut:p.tokenIn,true);
        address pool=IFstFactory(info.factory).getPool(p.tokenIn,p.tokenOut,uint24(bytes3(path[20:23])));
        if(pool.code.length==0) revert NoRoute();
        if(pool==feeReceiver) revert InvalidPath();
    }
    function _swapDirectV3(SwapParams calldata p,Branch calldata branch,uint256 budget) private returns(uint256 received) {
        uint256 inputBefore=_balance(p.tokenIn,address(this));
        uint256 recipientBefore=_balance(p.tokenOut,p.recipient);
        _pullExact(p.tokenIn,msg.sender,budget);
        IERC20(p.tokenIn).forceApprove(branch.adapter,budget);
        received=IFstAdapter(branch.adapter).executeTokenToToken(address(this),branch.v3Path,budget,0,p.recipient,p.deadline);
        IERC20(p.tokenIn).forceApprove(branch.adapter,0);
        if(_balance(p.tokenIn,address(this))!=inputBefore) revert InputNotConsumed();
        if(_balance(p.tokenOut,p.recipient)-recipientBefore!=received) revert TransferMismatch();
    }
    function _takeDirectFee(address token,uint256 amount,uint256 nominal) private returns(uint256 received) {
        if(nominal!=0&&msg.sender!=feeReceiver) {
            uint256 before=_balance(token,feeReceiver);
            IERC20(token).safeTransferFrom(msg.sender,feeReceiver,nominal);
            uint256 afterBalance=_balance(token,feeReceiver);
            if(afterBalance<=before||afterBalance-before>nominal) revert TransferMismatch();
            received=afterBalance-before;
        }
        emit DirectFeeCharged(msg.sender,token,amount,nominal,received);
        emit PlatformFeePaid(msg.sender,token,received);
        emit FeeCharged(msg.sender,token,amount,received,0);
    }
    function _swapHeld(SwapParams calldata p,Stage[] calldata stages,uint8 mode,address token,uint256 feeStage) private returns(uint256 received) {
        bool deliverEndpointDirectly=!_settlementAsset(p.tokenOut);
        uint256 recipientBefore=deliverEndpointDirectly?_balance(p.tokenOut,p.recipient):0;
        uint256 amount;
        if(p.tokenIn==address(0)) { if(msg.value!=p.amountIn) revert InvalidPath(); amount=msg.value; }
        else {
            if(msg.value!=0) revert InvalidPath();
            uint256 before=_balance(p.tokenIn,address(this)); uint256 payerBefore=_balance(p.tokenIn,msg.sender);
            IERC20(p.tokenIn).safeTransferFrom(msg.sender,address(this),p.amountIn);
            amount=_balance(p.tokenIn,address(this))-before;
            if(amount!=p.amountIn||_balance(p.tokenIn,msg.sender)!=payerBefore-p.amountIn) revert TransferMismatch();
        }
        uint256 fee;
        if(mode==0) { fee=_takeFee(token,amount,0); amount-=fee; }
        for(uint256 i;i<stages.length;i++) {
            address destination=deliverEndpointDirectly&&i+1==stages.length?p.recipient:address(this);
            amount=_executeStage(stages[i],amount,p.deadline,i,destination);
            if(mode!=0&&i+1==feeStage) { fee=_takeFee(token,amount,feeStage); amount-=fee; }
        }
        if(!deliverEndpointDirectly) {
            recipientBefore=_balance(p.tokenOut,p.recipient);
            _send(p.tokenOut,p.recipient,amount);
        }
        received=_balance(p.tokenOut,p.recipient)-recipientBefore;
        if(deliverEndpointDirectly&&received!=amount) revert TransferMismatch();
        if(received<p.minOut) revert BelowMinimum();
        emit SwapExecuted(msg.sender,p.tokenIn,p.tokenOut,p.amountIn,received,fee);
    }
    function _linearV2(Stage[] calldata stages) private pure returns(bool) {
        for(uint256 i;i<stages.length;i++) if(stages[i].branches.length!=1||stages[i].branches[0].kind!=0) return false;
        return true;
    }
    function _settlementAsset(address token) private view returns(bool) {
        return token!=BNCB&&(isFeeToken(token)||wrappedRegistrations[token]!=0);
    }
    function _requireSettlementRoute(Stage[] calldata stages) private view {
        for(uint256 i;i<stages.length;i++) {
            Stage calldata stage=stages[i];
            bool endpointIn=!_settlementAsset(stage.tokenIn);
            bool endpointOut=!_settlementAsset(stage.tokenOut);
            if(endpointIn||endpointOut) {
                if(endpointIn&&endpointOut) revert DirectRouteRequired();
                _requireExactV3Endpoint(stage,endpointIn?stage.tokenIn:stage.tokenOut,endpointIn?i==0:i+1==stages.length);
                continue;
            }
            for(uint256 j;j<stage.branches.length;j++) {
                Branch calldata branch=stage.branches[j];
                for(uint256 k;k<branch.path.length;k++) if(!_settlementAsset(branch.path[k])) revert DirectRouteRequired();
                if(branch.kind==1) {
                    if(!_settlementAsset(address(bytes20(branch.v3Path[:20])))||!_settlementAsset(address(bytes20(branch.v3Path[23:43])))) revert DirectRouteRequired();
                }
            }
        }
    }
    function _requireExactV3Endpoint(Stage calldata stage,address endpoint,bool terminal) private view {
        if(!terminal||endpoint.code.length==0||stage.branches.length!=1||stage.branches[0].kind!=1) revert DirectRouteRequired();
        Branch calldata branch=stage.branches[0];
        AdapterInfo memory info=adapterInfo[branch.adapter];
        if(info.factory!=PANCAKE_V3_FACTORY||info.wrapped!=WBNB||IFstAdapter(branch.adapter).router()!=PANCAKE_V3_ROUTER) revert DirectRouteRequired();
        if(endpoint==BNCB&&!_bncbIdentityVerified()) revert BncbIdentityChanged();
        if(!IFstExactV3Adapter(branch.adapter).supportsExactV3Transfers()) revert DirectRouteRequired();
    }
    function _pullExact(address token,address from,uint256 amount) private {
        if(amount==0) return;
        uint256 before=_balance(token,address(this));
        IERC20(token).safeTransferFrom(from,address(this),amount);
        if(_balance(token,address(this))-before!=amount) revert TransferMismatch();
    }
    function _fundPair(DirectHop memory hop,address from,uint256 amount) private returns(uint256 actual) {
        uint256 before=_balance(hop.tokenIn,hop.pair);
        if(from==address(this)) _send(hop.tokenIn,hop.pair,amount);
        else IERC20(hop.tokenIn).safeTransferFrom(from,hop.pair,amount);
        actual=_balance(hop.tokenIn,hop.pair)-before;
        if(actual==0||actual>amount) revert TransferMismatch();
    }
    function _wrap(address wrapped,uint256 amount) private {
        uint256 before=_balance(wrapped,address(this));uint256 nativeBefore=address(this).balance;
        IFstWrapped(wrapped).deposit{value:amount}();
        if(_balance(wrapped,address(this))-before!=amount||address(this).balance!=nativeBefore-amount) revert TransferMismatch();
    }
    function _unwrap(address wrapped,uint256 amount) private {
        uint256 before=_balance(wrapped,address(this));uint256 nativeBefore=address(this).balance;
        IFstWrapped(wrapped).withdraw(amount);
        if(_balance(wrapped,address(this))!=before-amount||address(this).balance-nativeBefore!=amount) revert TransferMismatch();
    }
    function _directHop(DirectHop memory hop,uint256 actual,address to) private returns(uint256 received) {
        address[] memory path=new address[](2);path[0]=hop.tokenIn;path[1]=hop.tokenOut;
        uint256[] memory amounts=IFstV2Quote(hop.dex).getAmountsOut(actual,path);
        if(amounts.length!=2||amounts[0]!=actual||amounts[1]==0) revert NoRoute();
        uint256 before=_balance(hop.tokenOut,to);
        IFstPair(hop.pair).swap(hop.zeroForOne?0:amounts[1],hop.zeroForOne?amounts[1]:0,to,bytes(""));
        received=_balance(hop.tokenOut,to)-before;
        if(received==0||received>amounts[1]) revert TransferMismatch();
    }
    function _swapDirectV2(SwapParams calldata p,Stage[] calldata stages,uint8 mode,address token,uint256 feeStage,DirectHop[] memory hops) private returns(uint256 received) {
        if(p.tokenIn==address(0)?msg.value!=p.amountIn:msg.value!=0) revert InvalidPath();
        uint256 recipientBefore=_balance(p.tokenOut,p.recipient);
        uint256 payerBefore=p.tokenIn==address(0)?0:_balance(p.tokenIn,msg.sender);
        uint256 amount=p.amountIn;uint256 fee;
        address source=p.tokenIn==address(0)?address(this):msg.sender;
        if(mode==0) {
            if(p.tokenIn!=address(0)) _pullExact(token,msg.sender,Math.mulDiv(amount,platformFeeBps,BPS));
            fee=_takeFee(token,amount,0);amount-=fee;
        }
        bool prefunded;uint256 stageInput=amount;
        for(uint256 i;i<hops.length;i++) {
            DirectHop memory hop=hops[i];Stage calldata stage=stages[hop.stage];
            bool stageStart=i==0||hops[i-1].stage!=hop.stage;
            if(stageStart) {
                stageInput=amount;
                if(stage.tokenIn==address(0)) { _wrap(hop.tokenIn,amount);source=address(this); }
            }
            if(!prefunded) amount=_fundPair(hop,source,amount);
            // Fee and native unwrap boundaries settle in this contract. Every
            // other intermediate token goes straight to the next pool, and a
            // final non-fee token goes straight to the user's recipient.
            bool boundary=hop.stageEnd&&(stage.tokenOut==address(0)||(mode!=0&&hop.stage+1==feeStage));
            bool last=i+1==hops.length;
            address destination=boundary?address(this):last?p.recipient:hops[i+1].pair;
            amount=_directHop(hop,amount,destination);
            prefunded=!boundary&&!last;
            if(hop.stageEnd) {
                if(stage.tokenOut==address(0)) _unwrap(hop.tokenOut,amount);
                if(amount<stage.minOut) revert BelowMinimum();
                emit StageExecuted(hop.stage,stage.tokenIn,stage.tokenOut,stageInput,amount);
                if(mode!=0&&hop.stage+1==feeStage) {
                    fee=_takeFee(token,amount,feeStage);amount-=fee;
                    // Fee settlement to the same address is not recipient trade output.
                    if(token==p.tokenOut&&p.recipient==feeReceiver) recipientBefore+=fee;
                }
            }
            if(boundary) {source=address(this);if(last) _send(p.tokenOut,p.recipient,amount);}
        }
        if(p.tokenIn!=address(0)) {
            uint256 expected=payerBefore-p.amountIn;
            // A fee receiver trading its own fee asset receives the platform
            // fee back, while the gross input budget was still paid in full.
            if(mode==0&&msg.sender==feeReceiver) expected+=fee;
            if(_balance(p.tokenIn,msg.sender)!=expected) revert TransferMismatch();
        }
        received=_balance(p.tokenOut,p.recipient)-recipientBefore;
        if(received<p.minOut) revert BelowMinimum();
        emit SwapExecuted(msg.sender,p.tokenIn,p.tokenOut,p.amountIn,received,fee);
    }
    function _takeFee(address token,uint256 base,uint256 stageIndex) private returns(uint256 fee) {
        fee=Math.mulDiv(base,platformFeeBps,BPS);
        if(fee!=0) {
            uint256 before=_balance(token,feeReceiver); _send(token,feeReceiver,fee);
            // Fee assets must settle the actual 0.3%; no silently taxed fee transfer.
            if(_balance(token,feeReceiver)-before!=fee) revert TransferMismatch();
        }
        emit PlatformFeePaid(msg.sender,token,fee); emit FeeCharged(msg.sender,token,base,fee,stageIndex);
    }
    function _executeStage(Stage calldata s,uint256 budget,uint256 deadline,uint256 index,address recipient) private returns(uint256 output) {
        if(budget==0) revert InvalidPath();
        uint256 beforeIn=_balance(s.tokenIn,address(this)); uint256 beforeOut=_balance(s.tokenOut,recipient); uint256 allocated;
        for(uint256 i;i<s.branches.length;i++) {
            Branch calldata b=s.branches[i];
            uint256 amount=i+1==s.branches.length?budget-allocated:Math.mulDiv(budget,b.weightBps,BPS);
            allocated+=amount; if(amount==0) continue;
            if(b.kind==2) {
                if(s.tokenIn==address(0)) IFstWrapped(WBNB).deposit{value:amount}(); else IFstWrapped(WBNB).withdraw(amount);
            } else {
                if(s.tokenIn!=address(0)) IERC20(s.tokenIn).forceApprove(b.adapter,amount);
                IFstAdapter ad=IFstAdapter(b.adapter);
                if(b.kind==0) {
                    if(s.tokenIn==address(0)) ad.swapExactEthForTokens{value:amount}(0,b.path,address(this),deadline);
                    else if(s.tokenOut==address(0)) ad.swapExactTokensForEth(address(this),amount,0,b.path,address(this),deadline);
                    else ad.swapExactTokensForTokens(address(this),amount,0,b.path,address(this),deadline);
                } else {
                    if(s.tokenIn==address(0)) ad.executeBuy{value:amount}(b.v3Path,0,recipient,deadline);
                    else if(s.tokenOut==address(0)) ad.executeSell(address(this),b.v3Path,amount,0,recipient,deadline);
                    else ad.executeTokenToToken(address(this),b.v3Path,amount,0,recipient,deadline);
                }
                if(s.tokenIn!=address(0)) IERC20(s.tokenIn).forceApprove(b.adapter,0);
            }
        }
        if(_balance(s.tokenIn,address(this))!=beforeIn-budget) revert InputNotConsumed();
        output=_balance(s.tokenOut,recipient)-beforeOut;
        if(output<s.minOut) revert BelowMinimum();
        emit StageExecuted(index,s.tokenIn,s.tokenOut,budget,output);
    }
    function _validate(SwapParams calldata p,Stage[] calldata stages,uint8 mode,address token,bool direct) private view returns(uint256 feeStage,DirectHop[] memory hops) {
        uint256 length=stages.length;
        if(length==0||length>6||stages[0].tokenIn!=p.tokenIn||stages[length-1].tokenOut!=p.tokenOut) revert InvalidPath();
        uint256 capacity;
        if(direct) {
            for(uint256 i;i<length;i++) {
                uint256 pathLength=stages[i].branches[0].path.length;
                if(pathLength<2||pathLength>4) revert InvalidPath();
                capacity+=pathLength-1;
            }
        }
        hops=new DirectHop[](capacity);uint256 hopIndex;
        address[] memory pools=new address[](54); uint256 count;
        for(uint256 i;i<length;i++) {
            Stage calldata s=stages[i];
            if(s.tokenIn==s.tokenOut||s.minOut==0||s.branches.length==0||s.branches.length>3||(i>0&&stages[i-1].tokenOut!=s.tokenIn)) revert InvalidPath();
            uint256 weights;
            for(uint256 j;j<s.branches.length;j++) {
                Branch calldata b=s.branches[j]; weights+=b.weightBps;
                if(b.weightBps==0) revert InvalidPath();
                if(b.kind==2) {
                    if(s.branches.length!=1||b.adapter!=address(0)||b.path.length!=0||b.v3Path.length!=0||!((s.tokenIn==address(0)&&s.tokenOut==WBNB)||(s.tokenIn==WBNB&&s.tokenOut==address(0)))) revert InvalidPath();
                    continue;
                }
                AdapterInfo memory info=adapterInfo[b.adapter];
                if(!info.enabled||info.kind!=b.kind) revert NoRoute();
                address input=s.tokenIn==address(0)?info.wrapped:s.tokenIn;
                address output=s.tokenOut==address(0)?info.wrapped:s.tokenOut;
                if(b.kind==0) {
                    if(b.path.length<2||b.path.length>4||b.v3Path.length!=0||b.path[0]!=input||b.path[b.path.length-1]!=output) revert InvalidPath();
                    address dex=direct?IFstAdapter(b.adapter).router():address(0);
                    for(uint256 k;k<b.path.length;k++) {
                        if(b.path[k]==address(0)) revert InvalidPath();
                        if(b.path[k]==BNCB) revert DirectRouteRequired();
                        for(uint256 n;n<k;n++) if(b.path[k]==b.path[n]) revert InvalidPath();
                        if(k>0) {
                            address hopIn=b.path[k-1];address hopOut=b.path[k];
                            address pair=IFstFactory(info.factory).getPair(hopIn,hopOut);
                            count=_rememberPool(pair,pools,count);
                            if(direct) {
                                address t0=IFstPair(pair).token0();address t1=IFstPair(pair).token1();
                                if(!((t0==hopIn&&t1==hopOut)||(t0==hopOut&&t1==hopIn))) revert InvalidPath();
                                // This call's validated identity and direction are
                                // reused by execution, never supplied by calldata.
                                hops[hopIndex++]=DirectHop(pair,hopIn,hopOut,dex,i,k+1==b.path.length,t0==hopIn);
                            }
                        }
                    }
                } else {
                    bytes calldata path=b.v3Path;
                    if(path.length!=43||b.path.length!=0) revert InvalidPath();
                    uint24 tier=uint24(bytes3(path[20:23]));
                    if(address(bytes20(path[:20]))!=input||address(bytes20(path[23:43]))!=output||input==output) revert InvalidPath();
                    count=_rememberPool(IFstFactory(info.factory).getPool(input,output,tier),pools,count);
                }
            }
            if(weights!=BPS) revert InvalidPath();
            if(mode==2&&s.tokenOut==token) { if(feeStage!=0||i+1==length) revert InvalidPath(); feeStage=i+1; }
        }
        if(mode==1) return (length,hops);
        if(mode==2&&feeStage==0) revert FeeRouteRequired();
    }
    function _rememberPool(address pool,address[] memory seen,uint256 count) private view returns(uint256) {
        if(pool.code.length==0) revert NoRoute();
        for(uint256 i;i<count;i++) if(seen[i]==pool) revert InvalidPath(); seen[count]=pool; return count+1;
    }
    function _balance(address token,address account) private view returns(uint256) { return token==address(0)?account.balance:IERC20(token).balanceOf(account); }
    function _send(address token,address to,uint256 amount) private {
        uint256 before=_balance(token,address(this));
        if(token==address(0)) { (bool ok,)=payable(to).call{value:amount}(""); if(!ok) revert TransferMismatch(); }
        else IERC20(token).safeTransfer(to,amount);
        if(_balance(token,address(this))!=before-amount) revert TransferMismatch();
    }
    function getAmountsOutVia(address adapter,uint256 amount,address[] calldata path) external view returns(uint256[] memory) {
        if(!adapterInfo[adapter].enabled||adapterInfo[adapter].kind!=0) revert NoRoute();
        return IFstV2Quote(IFstAdapter(adapter).router()).getAmountsOut(amount,path);
    }
    function getPairInfo(address adapter,address tokenA,address tokenB,address account) external view returns(address pair,address token0,address token1,uint256 reserve0,uint256 reserve1,uint256 supply,uint256 balance) {
        AdapterInfo memory info=adapterInfo[adapter]; if(!info.enabled||info.kind!=0) revert NoRoute();
        pair=IFstFactory(info.factory).getPair(tokenA,tokenB); if(pair==address(0)) return(pair,address(0),address(0),0,0,0,0);
        token0=IFstPair(pair).token0(); token1=IFstPair(pair).token1();
        (reserve0,reserve1,)=IFstPair(pair).getReserves(); supply=IFstPair(pair).totalSupply(); if(account!=address(0)) balance=IERC20(pair).balanceOf(account);
    }
    receive() external payable {}
}

/// @dev Runs only in the router that created it. It never writes a storage slot.
contract FstLinearExecutor {
    using SafeERC20 for IERC20;

    uint256 private constant BPS=10_000;
    uint256 private constant INPUT_FEE=0;
    uint256 private constant OUTPUT_FEE=1;
    uint256 private constant INTERMEDIATE_FEE=2;
    uint256 private constant SOLD_FEE=3;
    address private constant FST_V2=0x1B6C9c20693afDE803B27F8782156c0f892ABC2d;
    address private constant PANCAKE_V2=0x10ED43C718714eb63d5aA57B78B54704E256024E;
    address private constant PANCAKE_V3=0x1b81D678ffb9C0263b24A97847620C99d213eB14;
    address private constant FST_V2_FACTORY=0x9A272d734c5a0d7d84E0a892e891a553e8066dce;
    address private constant PANCAKE_V2_FACTORY=0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73;
    address private constant V3_FACTORY=0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address private constant WBNB=0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;

    FstSwap private immutable ROUTER=FstSwap(payable(msg.sender));

    struct Fee { uint256 mode; address token; address receiver; uint256 bps; uint256 stage; }
    struct Hop { address pool; address input; address output; address dex; bool zeroForOne; }
    struct Flow { uint256 amount; uint256 paid; uint256 inputFee; uint256 payerBefore; bool prefunded; }

    error Unauthorized();
    error Expired();
    error FeeConfigurationChanged();
    error InvalidPath();
    error NoRoute();
    error DirectRouteRequired();
    error TransferMismatch();
    error InputNotConsumed();
    error BelowMinimum();

    event SwapExecuted(address indexed user,address indexed tokenIn,address indexed tokenOut,uint256 amountIn,uint256 amountOut,uint256 fee);
    event PlatformFeePaid(address indexed payer,address indexed token,uint256 amount);
    event FeeCharged(address indexed payer,address indexed token,uint256 baseAmount,uint256 amount,uint256 stage);
    event DirectFeeCharged(address indexed payer,address indexed token,uint256 baseAmount,uint256 nominalFee,uint256 receivedFee);
    event StageExecuted(uint256 indexed stage,address indexed tokenIn,address indexed tokenOut,uint256 amountIn,uint256 amountOut);

    function swapLinearExactInput(SwapParams calldata p,Stage[] calldata stages) external payable returns(uint256) {
        return _swapLinear(p,stages,0);
    }

    function swapLinearExactInputViaRouter(SwapParams calldata p,Stage[] calldata stages,uint256 custodyMask) external payable returns(uint256) {
        if(custodyMask==0) revert InvalidPath();
        return _swapLinear(p,stages,custodyMask);
    }

    function _swapLinear(SwapParams calldata p,Stage[] calldata stages,uint256 custodyMask) private returns(uint256) {
        if(address(this)!=address(ROUTER)) revert Unauthorized();
        if(block.timestamp>p.deadline) revert Expired();
        if(p.configVersion!=ROUTER.feeConfigVersion()) revert FeeConfigurationChanged();
        if(p.amountIn==0||p.minOut==0||p.recipient==address(0)||p.recipient==address(this)||p.tokenIn==p.tokenOut
            ||(p.tokenIn==address(0)?msg.value!=p.amountIn:msg.value!=0)) revert InvalidPath();
        (Fee memory fee,Hop[] memory hops)=_plan(p,stages,custodyMask);

        Flow memory flow;
        flow.payerBefore=_balance(p.tokenIn,msg.sender);
        if(p.tokenIn!=address(0)&&flow.payerBefore<p.amountIn) revert TransferMismatch();
        flow.amount=p.amountIn;
        if(fee.mode==INPUT_FEE||fee.mode==SOLD_FEE) {
            flow.inputFee=Math.mulDiv(flow.amount,fee.bps,BPS);
            if(fee.mode==SOLD_FEE) {
                flow.paid=_takeSoldFee(fee,flow.amount,flow.inputFee);
            } else {
                if(p.tokenIn!=address(0)) _pullExact(p.tokenIn,flow.inputFee);
                flow.paid=_takeHeldFee(fee,flow.amount);
            }
            flow.amount-=flow.inputFee;
        }
        for(uint256 i;i<stages.length;i++) _advance(p,stages,hops,fee,flow,i,(custodyMask&(1<<i))!=0);

        if(p.tokenIn!=address(0)) {
            uint256 expected=flow.payerBefore-p.amountIn;
            if(msg.sender==fee.receiver) expected+=flow.inputFee;
            if(_balance(p.tokenIn,msg.sender)!=expected) revert TransferMismatch();
        }
        if(flow.amount<p.minOut) revert BelowMinimum();
        emit SwapExecuted(msg.sender,p.tokenIn,p.tokenOut,p.amountIn,flow.amount,flow.paid);
        return flow.amount;
    }

    function _advance(SwapParams calldata p,Stage[] calldata stages,Hop[] memory hops,Fee memory fee,Flow memory flow,uint256 index,bool custody) private {
        Stage calldata stage=stages[index];
        bool last=index+1==stages.length;
        bool feeBoundary=(fee.mode==OUTPUT_FEE||fee.mode==INTERMEDIATE_FEE)&&index+1==fee.stage;
        bool held=custody||feeBoundary||stage.tokenOut==address(0)||(!last&&stages[index+1].branches[0].kind==1);
        address destination=held?address(this):last?p.recipient:hops[index+1].pool;
        uint256 out=stage.branches[0].kind==0
            ?_v2(stage,hops[index],flow.amount,destination,index==0,flow.prefunded)
            :_v3(stage,hops[index],flow.amount,destination,index==0,p.deadline);
        if(out<stage.minOut) revert BelowMinimum();
        emit StageExecuted(index,stage.tokenIn,stage.tokenOut,flow.amount,out);
        flow.amount=out;
        if(feeBoundary) {
            flow.paid=_takeHeldFee(fee,out);
            flow.amount-=flow.paid;
        }
        if(last&&held) {
            uint256 before=_balance(p.tokenOut,p.recipient);
            _send(p.tokenOut,p.recipient,flow.amount);
            flow.amount=_increase(p.tokenOut,p.recipient,before);
        }
        flow.prefunded=!held;
    }

    function _plan(SwapParams calldata p,Stage[] calldata stages,uint256 custodyMask) private view returns(Fee memory fee,Hop[] memory hops) {
        uint256 length=stages.length;
        if(length==0||length>6||custodyMask>>(length-1)!=0||stages[0].tokenIn!=p.tokenIn||stages[length-1].tokenOut!=p.tokenOut) revert InvalidPath();
        (fee.mode,fee.token)=ROUTER.feePolicy(p.tokenIn,p.tokenOut);
        fee.receiver=ROUTER.feeReceiver();
        fee.bps=ROUTER.platformFeeBps();
        if(fee.mode==OUTPUT_FEE) fee.stage=length;
        hops=new Hop[](length);
        for(uint256 i;i<length;i++) {
            Stage calldata stage=stages[i];
            if(stage.tokenIn==stage.tokenOut||stage.minOut==0||stage.branches.length!=1
                ||(i!=0&&stages[i-1].tokenOut!=stage.tokenIn)
                ||(stage.tokenIn!=address(0)&&stage.tokenIn.code.length==0)
                ||(stage.tokenOut!=address(0)&&stage.tokenOut.code.length==0)) revert InvalidPath();
            if(fee.mode==INTERMEDIATE_FEE&&stage.tokenOut==fee.token) fee.stage=i+1;
            if(stage.tokenOut==address(0)&&i+1<length&&fee.stage!=i+1) revert InvalidPath();
            hops[i]=_hop(stage);
            if(hops[i].pool==fee.receiver) revert InvalidPath();
            for(uint256 j;j<=i;j++) {
                if(stages[j].tokenIn==stage.tokenOut||(j!=i&&hops[j].pool==hops[i].pool)) revert InvalidPath();
            }
        }
        if(custodyMask!=0) {
            for(uint256 i;i+1<length;i++) {
                if((custodyMask&(1<<i))==0) continue;
                if(stages[i].branches[0].kind!=1||stages[i+1].branches[0].kind!=0||stages[i].tokenOut==address(0)||fee.stage==i+1)
                    revert InvalidPath();
            }
        }
        if(fee.mode==INTERMEDIATE_FEE&&fee.stage==0) {
            fee.mode=SOLD_FEE;
            fee.token=p.tokenIn;
            fee.bps=ROUTER.DIRECT_FEE_BPS();
        }
        if(p.feeToken!=fee.token) revert FeeConfigurationChanged();
    }

    function _hop(Stage calldata stage) private view returns(Hop memory hop) {
        Branch calldata branch=stage.branches[0];
        if(branch.kind>1||branch.weightBps!=BPS) revert InvalidPath();
        (bool enabled,uint8 kind,address factory,address wrapped)=ROUTER.adapterInfo(branch.adapter);
        if(!enabled||kind!=branch.kind) revert NoRoute();
        hop.input=stage.tokenIn==address(0)?wrapped:stage.tokenIn;
        hop.output=stage.tokenOut==address(0)?wrapped:stage.tokenOut;
        if(hop.input==hop.output) revert InvalidPath();
        hop.dex=IFstAdapter(branch.adapter).router();
        if(kind==0) {
            if((hop.dex!=FST_V2||factory!=FST_V2_FACTORY)
                &&(hop.dex!=PANCAKE_V2||factory!=PANCAKE_V2_FACTORY)) revert DirectRouteRequired();
            if(branch.path.length!=2||branch.v3Path.length!=0||branch.path[0]!=hop.input||branch.path[1]!=hop.output) revert InvalidPath();
            hop.pool=IFstFactory(factory).getPair(hop.input,hop.output);
            if(hop.pool.code.length==0) revert NoRoute();
            address token0=IFstPair(hop.pool).token0();
            address token1=IFstPair(hop.pool).token1();
            hop.zeroForOne=token0==hop.input;
            if(hop.zeroForOne?token1!=hop.output:token0!=hop.output||token1!=hop.input) revert InvalidPath();
        } else {
            if(hop.dex!=PANCAKE_V3||factory!=V3_FACTORY||wrapped!=WBNB||!IFstExactV3Adapter(branch.adapter).supportsExactV3Transfers()) revert DirectRouteRequired();
            bytes calldata path=branch.v3Path;
            if(branch.path.length!=0||path.length!=43||address(bytes20(path[:20]))!=hop.input||address(bytes20(path[23:43]))!=hop.output) revert InvalidPath();
            hop.pool=IFstFactory(factory).getPool(hop.input,hop.output,uint24(bytes3(path[20:23])));
            if(hop.pool.code.length==0) revert NoRoute();
        }
    }

    function _v2(Stage calldata stage,Hop memory hop,uint256 amount,address to,bool first,bool prefunded) private returns(uint256 received) {
        if(!prefunded) {
            uint256 before=_balance(hop.input,hop.pool);
            if(stage.tokenIn==address(0)) {
                uint256 nativeBefore=address(this).balance;
                uint256 wrapBefore=_balance(hop.input,address(this));
                IFstWrapped(hop.input).deposit{value:amount}();
                if(_increase(hop.input,address(this),wrapBefore)!=amount||address(this).balance!=nativeBefore-amount) revert TransferMismatch();
                _send(hop.input,hop.pool,amount);
            } else if(first) {
                IERC20(hop.input).safeTransferFrom(msg.sender,hop.pool,amount);
            } else {
                _send(hop.input,hop.pool,amount);
            }
            uint256 funded=_increase(hop.input,hop.pool,before);
            if(funded==0||funded>amount) revert TransferMismatch();
            amount=funded;
        }
        address[] memory path=new address[](2);
        path[0]=hop.input;
        path[1]=hop.output;
        uint256[] memory amounts=IFstV2Quote(hop.dex).getAmountsOut(amount,path);
        if(amounts.length!=2||amounts[0]!=amount||amounts[1]==0) revert NoRoute();
        uint256 beforeOut=_balance(hop.output,to);
        IFstPair(hop.pool).swap(hop.zeroForOne?0:amounts[1],hop.zeroForOne?amounts[1]:0,to,bytes(""));
        received=_increase(hop.output,to,beforeOut);
        if(received==0||received>amounts[1]) revert TransferMismatch();
        if(stage.tokenOut==address(0)) {
            uint256 nativeBefore=address(this).balance;
            uint256 wrapBefore=_balance(hop.output,address(this));
            IFstWrapped(hop.output).withdraw(received);
            if(_balance(hop.output,address(this))!=wrapBefore-received||address(this).balance-nativeBefore!=received) revert TransferMismatch();
        }
    }

    function _v3(Stage calldata stage,Hop memory hop,uint256 amount,address to,bool first,uint256 deadline) private returns(uint256 received) {
        Branch calldata branch=stage.branches[0];
        if(first&&stage.tokenIn!=address(0)) _pullExact(stage.tokenIn,amount);
        uint256 payerBefore=_balance(stage.tokenIn,address(this));
        uint256 recipientBefore=_balance(stage.tokenOut,to);
        uint256 poolInput=_balance(hop.input,hop.pool);
        uint256 poolOutput=_balance(hop.output,hop.pool);
        IFstAdapter adapter=IFstAdapter(branch.adapter);
        if(stage.tokenIn==address(0)) {
            received=adapter.executeBuy{value:amount}(branch.v3Path,0,to,deadline);
        } else {
            IERC20(stage.tokenIn).forceApprove(branch.adapter,amount);
            received=stage.tokenOut==address(0)
                ?adapter.executeSell(address(this),branch.v3Path,amount,0,to,deadline)
                :adapter.executeTokenToToken(address(this),branch.v3Path,amount,0,to,deadline);
            IERC20(stage.tokenIn).forceApprove(branch.adapter,0);
        }
        if(_balance(stage.tokenIn,address(this))!=payerBefore-amount) revert InputNotConsumed();
        if(received==0||received>poolOutput||_increase(stage.tokenOut,to,recipientBefore)!=received
            ||_increase(hop.input,hop.pool,poolInput)!=amount||_balance(hop.output,hop.pool)!=poolOutput-received) revert TransferMismatch();
    }

    function _takeSoldFee(Fee memory fee,uint256 base,uint256 nominal) private returns(uint256 received) {
        if(nominal!=0&&msg.sender!=fee.receiver) {
            uint256 before=_balance(fee.token,fee.receiver);
            IERC20(fee.token).safeTransferFrom(msg.sender,fee.receiver,nominal);
            received=_increase(fee.token,fee.receiver,before);
            if(received==0||received>nominal) revert TransferMismatch();
        }
        emit DirectFeeCharged(msg.sender,fee.token,base,nominal,received);
        _emitFee(fee,base,received);
    }

    function _takeHeldFee(Fee memory fee,uint256 base) private returns(uint256 amount) {
        amount=Math.mulDiv(base,fee.bps,BPS);
        if(amount!=0) {
            uint256 before=_balance(fee.token,fee.receiver);
            _send(fee.token,fee.receiver,amount);
            if(_increase(fee.token,fee.receiver,before)!=amount) revert TransferMismatch();
        }
        _emitFee(fee,base,amount);
    }

    function _emitFee(Fee memory fee,uint256 base,uint256 amount) private {
        emit PlatformFeePaid(msg.sender,fee.token,amount);
        emit FeeCharged(msg.sender,fee.token,base,amount,fee.stage);
    }

    function _pullExact(address token,uint256 amount) private {
        if(amount==0) return;
        uint256 before=_balance(token,address(this));
        IERC20(token).safeTransferFrom(msg.sender,address(this),amount);
        if(_increase(token,address(this),before)!=amount) revert TransferMismatch();
    }

    function _send(address token,address to,uint256 amount) private {
        uint256 before=_balance(token,address(this));
        if(token==address(0)) {
            (bool ok,)=payable(to).call{value:amount}("");
            if(!ok) revert TransferMismatch();
        } else {
            IERC20(token).safeTransfer(to,amount);
        }
        if(_balance(token,address(this))!=before-amount) revert TransferMismatch();
    }

    function _increase(address token,address account,uint256 before) private view returns(uint256) {
        uint256 afterBalance=_balance(token,account);
        if(afterBalance<before) revert TransferMismatch();
        return afterBalance-before;
    }

    function _balance(address token,address account) private view returns(uint256) {
        return token==address(0)?account.balance:IERC20(token).balanceOf(account);
    }
}
