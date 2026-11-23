import Testing

/// Every suite is nested in this one, so they run one after another: they
/// share process-wide state (the data folder, the made-up browsers'
/// location), which suites running side by side would trample.
@Suite(.serialized) enum AllTests {}
