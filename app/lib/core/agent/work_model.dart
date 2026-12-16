import '../ai/first_channel_model.dart';
import '../ai/model_profile.dart';
import '../database/app_database.dart';

class WorkModel {
  const WorkModel(this.model, this.effort);
  final DeepSeekModelProfile model;
  final ReasoningEffort effort;
  // Pre-upgrade commission overrides can still be present in a backup.
  // The work window follows the first channel on every new turn.
  static Future<WorkModel> read(AppDatabase db) async {
    return WorkModel(
      await FirstChannelModel.read(db),
      await FirstChannelModel.readEffort(db),
    );
  }
}
