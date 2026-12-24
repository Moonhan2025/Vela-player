import '../../testing/vela_test_bridge.dart' as qa show WorkspaceBridgeState, VelaTestBridge;

typedef WorkspaceBridgeState = qa.WorkspaceBridgeState;

// The shell only publishes and detaches its probe. It cannot start the server.
const attachWorkspaceProbe = qa.VelaTestBridge.attachWorkspaceProbe;
const detachWorkspaceProbe = qa.VelaTestBridge.detachWorkspaceProbe;
