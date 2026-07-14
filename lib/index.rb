require 'json'
require 'octokit'
require_relative './services/merge_branch_service'

def presence(value)
  return nil if value == ""

  value
end

Octokit.configure do |c|
  c.api_endpoint = ENV['GITHUB_API_URL']
end

@event = JSON.parse(File.read(ENV['GITHUB_EVENT_PATH']))
@head_to_merge = presence(ENV['INPUT_HEAD_TO_MERGE']) || presence(ENV['INPUT_FROM_BRANCH']) || presence(ENV['GITHUB_SHA']) # or brach name
@repository = ENV['GITHUB_REPOSITORY']
@github_token = presence(ENV['INPUT_GITHUB_TOKEN']) || presence(ENV['GITHUB_TOKEN'])

inputs = {
  type: presence(ENV['INPUT_TYPE']) || MergeBrachService::TYPE_LABELED, # labeled | comment | now
  label_name: ENV['INPUT_LABEL_NAME'],
  target_branches: JSON.parse(ENV['INPUT_TARGET_BRANCHES'])
}

MergeBrachService.validate_inputs!(inputs)
service = MergeBrachService.new(inputs, @event)

if service.valid?
  @client = Octokit::Client.new(access_token: @github_token)

  max_threads = 10
  batch_delay = 1 # seconds between batches to avoid GitHub secondary rate limits
  results = []
  mutex = Mutex.new

  batches = inputs[:target_branches].each_slice(max_threads).to_a
  batches.each_with_index do |batch, batch_index|
    threads = batch.map do |target_branch|
      Thread.new(target_branch) do |branch|
        client = Octokit::Client.new(access_token: @github_token)
        comparison = client.compare(@repository, branch, @head_to_merge)
        result = if comparison.status == 'identical' && presence(ENV['INPUT_DISABLE_FASTFORWARDS']) && ENV['INPUT_DISABLE_FASTFORWARDS'] == "true"
          { branch: branch, status: :skipped }
        else
          commit_message = "Merging #{@head_to_merge} into #{branch}"
          begin
            client.merge(@repository, branch, @head_to_merge, { commit_message: commit_message })
            { branch: branch, status: :success }
          rescue Octokit::Conflict => e
            { branch: branch, status: :conflict }
          rescue => e
            { branch: branch, status: :failed, error: e.message }
          end
        end
        mutex.synchronize { results << result }
      end
    end
    threads.each(&:join)
    sleep(batch_delay) unless batch_index == batches.length - 1
  end

  results.each do |result|
    case result[:status]
    when :skipped
      puts "Neutral: skip fastforward merge target_branch: #{result[:branch]} @head_to_merge: #{@head_to_merge}"
    when :success
      puts "✅ Completed: Finish merge branch #{@head_to_merge} to #{result[:branch]}"
    when :conflict
      puts "❌ MERGE CONFLICT: #{result[:branch]}"
    when :failed
      puts "❌ FAILED: #{result[:branch]} - #{result[:error]}"
    end
  end

  failed_branches = results.select { |r| r[:status] == :conflict || r[:status] == :failed }.map { |r| r[:branch] }

  unless failed_branches.empty?
    puts ""
    puts "=============================="
    puts "❌ MERGE FAILURES (#{failed_branches.length})"
    puts "=============================="
    failed_branches.each { |b| puts "  - #{b}" }
    puts ""
    puts "Resolve these conflicts manually then re-run the deploy."
    exit 1
  end
else
  puts "Neutral: skip merge target_branch: #{inputs[:target_branches]} @head_to_merge: #{@head_to_merge}"
end
