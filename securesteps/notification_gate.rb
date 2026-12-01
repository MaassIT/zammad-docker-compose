# The original create event and the webhook response arrive on independent
# workers. Keep their rendezvous on the original article, under a row lock.
module SecureStepsNotificationGate
  KEY = 'securesteps_notification_gate'.freeze
  SETTING = 'securesteps_notification_gate_first_id'.freeze

  def self.original(ticket)
    return unless ticket && ticket.group_id != 5
    return unless ticket.create_article_sender_id == 2 && [1, 5, 11].include?(ticket.create_article_type_id)

    floor = Setting.find_by(name: SETTING)&.state_current&.fetch('value', nil)
    return unless floor && ticket.id >= floor

    ticket.articles.reorder(:id).first
  end

  def self.record(article, key, value)
    article.with_lock do
      data = (article.preferences[KEY] || {}).dup
      return if data.key?(key)

      data[key] = value
      article.update_columns(preferences: article.preferences.merge(KEY => data))
      ReleaseJob.perform_later(article.id) if data['event'] && data['verdict']
    end
  end

  def self.verdict(body, ticket)
    result = JSON.parse(body)
    return unless result.is_a?(Hash) && result['ok'] == true && result['dry_run'] == false
    return unless result['ticket_id'].to_s == ticket.id.to_s && result['ticket_number'].to_s == ticket.number.to_s

    case result['action']
    when 'close_spam' then 'spam'
    when 'tag_anbieterpost' then 'vendor'
    when 'skip_protected'
      'clear' if result['reason'] == 'bewerbungshinweis'
    when 'pass_through'
      reason = result['reason']
      return 'clear' if %w[legitimate bewerbung bewerbung_api bewerbung_llm].include?(reason)
      return unless %w[llm_unsicher llm_anbieter_widerspruch konflikt_mit_geschaeftspost].include?(reason)
      return unless %w[legitimate uncertain anbieterpost spam scam].include?(result['llm_class'])

      result['llm_class'] == 'legitimate' && reason == 'llm_unsicher' ? 'clear' : 'review'
    end
  rescue JSON::ParserError
    nil
  end

  module Webhook
    private

    def request
      return super unless webhook_id.to_i == 3 && trigger.id == 11 && event_type.to_s == 'create'
      original = SecureStepsNotificationGate.original(ticket)
      return super unless original && article&.id == original.id

      response = super
      return response unless response.success?

      verdict = SecureStepsNotificationGate.verdict(response.body, ticket)
      raise TriggerWebhookJob::RequestError, 'Spamfilter ohne verwertbares Prüfergebnis' unless verdict

      SecureStepsNotificationGate.record(original, 'verdict', verdict)
      response
    end
  end

  module Notification
    def perform
      return super if @params[:securesteps_released] || @item[:object] != 'Ticket'
      original = SecureStepsNotificationGate.original(ticket)
      return super unless original

      if @item[:type] == 'create'
        SecureStepsNotificationGate.record(original, 'event', {
          'user_id' => @item[:user_id], 'interface_handle' => @params[:interface_handle],
          'silent' => !!@params[:disable_notification],
        })
        return
      end

      data = original.preferences[KEY] || {}
      return unless data['released_at']
      return if data['verdict'] == 'spam' && ticket.tag_list.include?('spam')
      return if @item[:created_at] && @item[:created_at].to_time <= Time.iso8601(data['released_at'])

      super
    end
  end

end

Rails.application.config.to_prepare do
  class SecureStepsNotificationGate::ReleaseJob < ApplicationJob
    def perform(article_id)
      article = Ticket::Article.find_by(id: article_id)
      return unless article

      article.with_lock do
        data = article.preferences.fetch(SecureStepsNotificationGate::KEY).dup
        return if data['released_at']

        ticket = article.ticket
        event = data.fetch('event')
        verdict = data.fetch('verdict')
        unless verdict == 'spam' || ticket.group_id == 5 || ticket.tag_list.include?('spam')
          item = { object: 'Ticket', object_id: ticket.id, article_id: article.id,
                   type: 'create', user_id: event['user_id'], created_at: article.created_at }
          acknowledge(ticket, article, item) if verdict == 'clear'
          Transaction::Notification.new(item, securesteps_released: true, interface_handle: event['interface_handle'],
                                        disable_notification: event['silent']).perform
        end
        data['released_at'] = Time.current.iso8601(6)
        article.update_columns(preferences: article.reload.preferences.merge(SecureStepsNotificationGate::KEY => data))
      end
    end

    private

    def acknowledge(ticket, article, item)
      return if article.internal? || article.preferences['send-auto-response'] == false
      return if ticket.tag_list.intersect?(%w[anbieterpost auto-reply-sent])
      return if ticket.articles.where(sender_id: 1, internal: false).exists?

      template = Trigger.find(1)
      count, = Ticket.selectors(template.condition, limit: 1, execution_time: true, access: 'ignore',
                                ticket_action: 'create', ticket_id: ticket.id, article_id: article.id,
                                current_user: User.lookup(id: item[:user_id]))
      return if count.zero?

      # Only replay the original email action, never unrelated create triggers.
      Transaction.execute(disable: %w[Transaction::Trigger Transaction::Notification]) do
        before = ticket.articles.where(sender_id: 3, type_id: 1).count
        ticket.perform_changes(template, 'trigger', item, 1)
        ticket.tag_add('auto-reply-sent', 1) if ticket.articles.where(sender_id: 3, type_id: 1).count > before
      end
    end
  end
  Transaction::Notification.prepend(SecureStepsNotificationGate::Notification)
  TriggerWebhookJob.prepend(SecureStepsNotificationGate::Webhook)
end
