#!/usr/bin/ruby
#
# This file is part of CPEE-HISTORY.
#
# CPEE-HISTORY is free software: you can redistribute it and/or
# modify it under the terms of the GNU General Public License as published
# by the Free Software Foundation, either version 3 of the License, or (at
# your option) any later version.
#
# CPEE-HISTORY is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General
# Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with CPEE-HISTORY (file LICENSE in the main directory). If not, see
# <http://www.gnu.org/licenses/>.

require 'riddl/server'
require 'json'
require 'date'
require 'fileutils'
require 'open3'
require 'xml/smart'

module CPEE
  module History
    SERVER = File.expand_path(File.join(__dir__,'implementation.xml'))
    COMMIT_WORKERS = 8
    QUEUES = {} # uuid => waiting jobs, the first one is being committed
    QUEUES_LOCK = Mutex.new
    READY = Queue.new # uuids of instances with waiting jobs
    CONNECTIONS = {}
    CONNECTIONS_LOCK = Mutex.new

    def self::notify(uuid) #{{{
      CONNECTIONS_LOCK.synchronize do
        CONNECTIONS.fetch(uuid,[]).each { |c| c.send('commit') }
      end
    end #}}}
    def self::heartbeat #{{{
      CONNECTIONS_LOCK.synchronize do
        CONNECTIONS.each_value { |cs| cs.each { |c| c.send_with_id('','heartbeat') } }
      end
    end #}}}

    def self::git(dir,*args) #{{{
      # no shell. The explicit git-dir makes sure that a repository around dir
      # (e.g. the code of this service) is never used by accident
      Open3.capture3('git','--git-dir=.git',*args,chdir: dir)
    end #}}}
    def self::repo?(dir) #{{{
      File.exist?(File.join(dir,'.git'))
    end #}}}

    def self::enqueue(history,uuid,file,doc,message) #{{{
      QUEUES_LOCK.synchronize do
        jobs = (QUEUES[uuid] ||= [])
        jobs << { :history => history, :file => file, :doc => doc, :message => message }
        READY << uuid if jobs.length == 1
      end
    end #}}}
    def self::commit(uuid,job) #{{{
      dir = File.join(job[:history],uuid)
      filename = File.join(dir,job[:file])
      # no message: describe the difference to the file, which is always the
      # previous version, as it is only written here
      message = job[:message] || changes_message(filename,job[:doc],job[:file])
      return if message.nil? # nothing changed
      FileUtils.mkdir_p(dir)
      unless repo?(dir)
        _, err, status = Open3.capture3('git','init','-q','--template=',chdir: dir)
        raise err unless status.success?
      end
      # the file is written right before its commit, so that every change ends up
      # in a commit of its own
      File.write(filename,job[:doc])
      _, err, status = git(dir,'add','--',job[:file])
      raise err unless status.success?
      _, _, status = git(dir,'diff','--cached','--quiet')
      return if status.success? # nothing changed
      _, err, status = git(dir,'-c','user.name=E. L. Brown','-c','user.email=dev@null.com','commit','-q','-m',message)
      raise err unless status.success?
      notify(uuid)
    rescue => e
      warn 'git commit of ' + File.join(uuid,job[:file]) + ' failed: ' + e.message
    end #}}}
    def self::start_workers #{{{
      # instances are committed in parallel, the changes of one instance in order
      COMMIT_WORKERS.times do
        Thread.new do
          loop do
            uuid = READY.pop
            commit(uuid,QUEUES_LOCK.synchronize { QUEUES[uuid].first })
            QUEUES_LOCK.synchronize do
              QUEUES[uuid].shift
              QUEUES[uuid].empty? ? QUEUES.delete(uuid) : READY << uuid
            end
          end
        end
      end
    end #}}}
    def self::finish_queues #{{{
      # stop and restart repeat their signal until the process is gone, and kill
      # it after about 30 seconds
      %w(INT TERM HUP).each { |s| Signal.trap(s,'IGNORE') }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 25
      until QUEUES_LOCK.synchronize { QUEUES.empty? }
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          warn 'stopped with uncommitted changes'
          break
        end
        sleep 0.05
      end
    end #}}}

    module Util #{{{
      def get_commits(history,instance)
        dir = File.join(history,instance)
        return [] unless CPEE::History::repo?(dir)
        out, _, status = CPEE::History::git(dir,'log','--format=%H%x09%aI%x09%s')
        return [] unless status.success?
        out.split("\n").map do |line|
          uuid, time, message = line.split("\t",3)
          { :uuid => uuid, :time => DateTime.parse(time), :message => message.to_s }
        end
      end

      def get_file_in_commit(history,instance,file,commit)
        # empty string if the file does not exist in that commit
        return '' unless commit =~ /\A[0-9a-f]{4,64}\z/
        dir = File.join(history,instance)
        return '' unless CPEE::History::repo?(dir)
        out, _, status = CPEE::History::git(dir,'show',commit + ':' + file)
        status.success? ? out : ''
      end

      def hash_to_xml(hash,root_name)
        doc = XML::Smart.string("<#{root_name}></#{root_name}>")
        hash.each() { |k,v|
          begin
            doc.root().append(XML::Smart.string("<#{k}>#{v}</#{k}>").root())
          rescue
            doc.root().add(k.to_s,v.to_s)
          end
        }
        return doc
      end

      def changes_message(filename,doc,what)
        old = if File.exist?(filename) && !File.zero?(filename)
          XML::Smart.string(File.read(filename)).root().find('*').map { |e| [e.qname.name, e.dump] }.to_h
        else
          {}
        end
        new = doc.root().find('*').map { |e| [e.qname.name, e.dump] }.to_h
        parts = []
        changed = new.keys.select { |k| old.key?(k) && old[k] != new[k] }
        added = new.keys - old.keys
        removed = old.keys - new.keys
        parts << 'changed: ' + changed.join(', ') if changed.any?
        parts << 'added: ' + added.join(', ') if added.any?
        parts << 'removed: ' + removed.join(', ') if removed.any?
        parts.empty? ? nil : what + ' ' + parts.join('; ')
      end
    end #}}}
    extend Util

    class SaveFromCpeeStream < Riddl::Implementation #{{{
      include Util
      def response
        type = @p[0].value()
        topic = @p[1].value()
        event = @p[2].value()
        content = JSON.parse(@p[3].value().read())
        uuid = content['instance-uuid']
        if(Dir.exist?(File.join(@a[0][:history_dir],uuid)).!()) then
          FileUtils.mkdir(File.join(@a[0][:history_dir],uuid))
        end
        pp uuid
        pp type
        pp topic
        pp event
        pp content

        to_write = nil
        message = nil
        if(type == 'event' && topic == 'description' && (event == 'change')) then
          dslx = content['content']['dslx'].to_s
          message = XML::Smart.string(dslx).root().attributes['change'] unless dslx.strip.empty?
          message = 'description changed' if message.nil? || message.strip.empty?
          to_write = XML::Smart.string(content['content']['description'])
          to_write.root().attributes.delete_at!('change')
        elsif(type == 'event' && ['dataelements','endpoints','attributes'].include?(topic) && event == 'modify') then
          to_write = hash_to_xml(content['content']['values'],topic)
        end
        if(to_write.nil?().!()) then
          CPEE::History::enqueue(@a[0][:history_dir],uuid,topic,to_write,message)
          return Riddl::Parameter::Complex.new("json","application/json",{:updated_file => File.join(@a[0][:history_dir],uuid,topic)}.to_json())
        else
          return Riddl::Parameter::Complex.new("json","application/json",{:error => 'no file or to_write'}.to_json())
        end
      end
    end #}}}

    class GetInstances < Riddl::Implementation #{{{
      include Util
      def response
        return Riddl::Parameter::Complex.new("json","application/json",{:instances => Dir.children(@a[0][:history_dir]).filter() { |el| el.start_with?('.').!() }.sort() { |a,b| a <=> b }}.to_json())
      end
    end #}}}

    class GetCommits < Riddl::Implementation #{{{
      include Util
      def response
        history = @a[0][:history_dir]
        commits = get_commits(history,@r[-2])
        return Riddl::Parameter::Complex.new("json","application/json",{:commits => commits}.to_json())
      end
    end #}}}

    class CommitsSSE < Riddl::SSEImplementation #{{{
      def onopen
        @uuid = @r[-2]
        CONNECTIONS_LOCK.synchronize do
          (CONNECTIONS[@uuid] ||= []) << self
        end
        true
      end

      def onclose
        CONNECTIONS_LOCK.synchronize do
          CONNECTIONS[@uuid]&.delete(self)
          CONNECTIONS.delete(@uuid) if CONNECTIONS[@uuid]&.empty?
        end
      end
    end #}}}

    class GetFile < Riddl::Implementation #{{{
      include Util
      def response
        history = @a[0][:history_dir]
        file = @r[-1]
        commit = @r[-2]
        instance = @r[-4]
        file_content = get_file_in_commit(history,instance,file,commit)
        ret = !file_content.strip.empty? ? XML::Smart.string(file_content) : XML::Smart.string("<#{file}></#{file}>")
        return Riddl::Parameter::Complex.new("xml","application/xml",ret.to_s())
      end
    end #}}}

    class GetTestsetFile < Riddl::Implementation #{{{
      include Util
      def response
        history = @a[0][:history_dir]
        commit = @r[-2]
        instance = @r[-4]
        description = get_file_in_commit(history,instance,'description',commit)
        dataelements = get_file_in_commit(history,instance,'dataelements',commit)
        endpoints = get_file_in_commit(history,instance,'endpoints',commit)
        attributes = get_file_in_commit(history,instance,'attributes',commit)
        description_xml = !description.strip.empty? ? XML::Smart.string(description) : XML::Smart.string('<description xmlns="http://cpee.org/ns/description/1.0"></description>')
        dataelements_xml = !dataelements.strip.empty? ? XML::Smart.string(dataelements) : XML::Smart.string('<dataelements></dataelements>')
        endpoints_xml = !endpoints.strip.empty? ? XML::Smart.string(endpoints) : XML::Smart.string('<endpoints></endpoints>')
        attributes_xml = !attributes.strip.empty? ? XML::Smart.string(attributes) : XML::Smart.string('<attributes></attributes>')
        testset = XML::Smart.string(File.read(File.join(__dir__,'testset_skeleton.xml')))
        testset.register_namespace(:properties,'http://cpee.org/ns/properties/2.0')
        testset.register_namespace(:description,'http://cpee.org/ns/description/1.0')
        testset.find('properties:testset/properties:dataelements').first().replace_by(dataelements_xml.root())
        testset.find('properties:testset/properties:endpoints').first().replace_by(endpoints_xml.root())
        testset.find('properties:testset/properties:attributes').first().replace_by(attributes_xml.root())
        testset.find('properties:testset/properties:description/description:description').first().replace_by(description_xml.root())
        return Riddl::Parameter::Complex.new("xml","application/xml",testset.to_s())
      end
    end #}}}


    def self::implementation(opts)
      opts[:base]        ||= Dir.pwd
      opts[:history_dir]   = File.expand_path(opts[:history_dir] || 'history', opts[:base])
      FileUtils.mkdir_p opts[:history_dir]

      Proc.new do
        startup do
          CPEE::History::start_workers
          # not cleanup: it runs inside the signal handler (no locks possible), and not on restart
          ::Kernel::at_exit { CPEE::History::finish_queues }
        end

        parallel do
          loop do
            CPEE::History::heartbeat
            sleep 15
          end
        end

        on resource do
          run SaveFromCpeeStream, opts if post
          on resource 'instances' do
            run GetInstances, opts if get
            on resource '[a-zA-Z\d_-]+' do
              on resource 'commits' do
                run GetCommits, opts if get
                run CommitsSSE, opts if sse
                on resource '[a-zA-Z\d_-]+' do
                  on resource 'description' do
                    run GetFile, opts if get
                  end
                  on resource 'dataelements' do
                    run GetFile, opts if get
                  end
                  on resource 'endpoints' do
                    run GetFile, opts if get
                  end
                  on resource 'attributes' do
                    run GetFile, opts if get
                  end
                  on resource 'testset' do
                    run GetTestsetFile, opts if get
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
