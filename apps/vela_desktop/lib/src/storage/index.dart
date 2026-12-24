// Business consumers only. Database internals stay in storage.
export 'credentials/credential_store.dart'
    show CredentialStore, CredentialFailure, CredentialStoreException, CredentialStoreUnavailableException;
export 'credentials/win32_dpapi_credential_store.dart' show Win32DpapiCredentialStore;
export 'file_offline_danmaku_archive.dart' show FileOfflineDanmakuArchive;
export 'legacy_library_migration.dart'
    show libraryRoot, BindingEvidenceView, BindingEvidenceWriter, HistoryRow;
export 'library_recovery.dart' show classifyLibraryFailure, withLibraryLock;
export 'sqlite_library_repository.dart' show SqliteLibraryRepository;
export 'stream_repository.dart' show StreamLibraryRepository, StreamPackageAssignmentRepository;
export 'stream_repository/models.dart'
    show StreamProgressTimelineKind, StreamProgressPartition, StreamProgress, StreamBinding,
        StreamRuleSnapshot, StreamRuleSnapshotSaveOutcome, StreamRuleSnapshotSaveResult, StreamFavorite;
export 'stream_repository/package_models.dart'
    show StreamPackageAssignmentAction, StreamPackageAssignmentTarget, StreamPackageAssignmentItem,
        StreamPackageStoredItem, StreamPackageRevertResult, StreamPackageAssignmentState,
        StreamPackageAssignmentFault, StreamPackageCommitRequest, StreamPackageCommitResult,
        StreamPackageRevertRequest;
export 'stream_repository/validation.dart' show StreamStorageRejected;
