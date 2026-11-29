/// Sign-in, account API and document sync for Dhiva Developer Cloud.
///
/// Pure Dart, for the desktop apps and their command-line tools. Until a
/// person signs in, nothing in this library makes a network request of any
/// kind. Start with [DhivaCloud].
library;

export 'src/api/cloud_api.dart' show CloudApi;
export 'src/api/models.dart' show Me, Organization, Project, User, Workspace;
export 'src/auth/auth.dart' show Auth, BrowserOpener;
export 'src/auth/auth_state.dart'
    show AuthState, SessionExpired, SignedIn, SignedOut, SigningIn;
export 'src/auth/file_token_store.dart' show FileTokenStore;
export 'src/auth/pkce.dart' show Pkce;
export 'src/auth/token_store.dart'
    show MemoryTokenStore, StoredSession, TokenStore;
export 'src/client.dart' show DhivaCloud;
export 'src/config.dart'
    show Clock, DhivaCloudConfig, SocketConnector, WebSocketConnector;
export 'src/errors.dart';
export 'src/sync/canonical_json.dart' show canonicalJson, contentHash;
export 'src/sync/conflict.dart'
    show
        ConflictReason,
        ConflictResolution,
        ConflictResolver,
        DuplicateDoc,
        SyncConflict,
        conflictCopyId,
        keepBothResolver;
export 'src/sync/document.dart' show DocKey, DocKinds, LocalDoc, RemoteDoc;
export 'src/sync/file_sync_state_store.dart' show FileSyncStateStore;
export 'src/sync/local_doc_store.dart' show LocalDocStore;
export 'src/sync/sync_engine.dart' show SyncEngine;
export 'src/sync/sync_report.dart'
    show
        DocSyncError,
        DocumentRejectedException,
        InvalidDocException,
        ResolvedConflict,
        SyncReport;
export 'src/sync/sync_state_store.dart'
    show
        DocSyncRecord,
        MemorySyncStateStore,
        SyncStateStore,
        WorkspaceSyncState;
