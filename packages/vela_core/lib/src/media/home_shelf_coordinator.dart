/// Reads and manages the recent series displayed on the home landing view.
abstract interface class HomeShelfCoordinator<T> {
  List<T> get entries;
  Future<void> open(T entry);
  Future<void> remove(String locator);
}
